// Package deploy is famd's deploy pipeline: a CI job hands famd its
// Forgejo Actions ID token and the repository at a commit; famd builds it in
// the tenant's builder, pushes the image, applies the FamilyApps and waits
// until they are live, streaming progress back to the job.
package deploy

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"

	"github.com/coreos/go-oidc/v3/oidc"
)

// CIClaims are the Forgejo Actions ID token claims famd relies on (GitHub's
// names; Forgejo follows them).
type CIClaims struct {
	Repository      string `json:"repository"`       // owner/name
	RepositoryOwner string `json:"repository_owner"` // the tenant
	Ref             string `json:"ref"`              // refs/heads/main
	SHA             string `json:"sha"`
	RunNumber       any    `json:"run_number"` // string or number; absent on some versions
	WorkflowRef     string `json:"workflow_ref"`
}

// RepoName is the repository's name without its owner.
func (c *CIClaims) RepoName() string {
	_, name, _ := strings.Cut(c.Repository, "/")
	return name
}

// Run returns the run number, or -1 when the token carries none.
func (c *CIClaims) Run() int64 {
	switch v := c.RunNumber.(type) {
	case float64:
		return int64(v)
	case string:
		if n, err := strconv.ParseInt(v, 10, 64); err == nil {
			return n
		}
	}
	return -1
}

// Verifier checks CI tokens. Discovery happens on first use (not at start):
// famd must come up even when git.bcnelson.dev is unreachable.
type Verifier struct {
	Issuer   string
	Audience string
	Branch   string // only pushes to this branch deploy
	Tenants  map[string]bool

	mu       sync.Mutex
	verifier *oidc.IDTokenVerifier
}

var ErrUnauthorized = errors.New("unauthorized")

func (v *Verifier) get(ctx context.Context) (*oidc.IDTokenVerifier, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.verifier != nil {
		return v.verifier, nil
	}
	// go-oidc keeps this context for later key refreshes: it must outlive
	// the request that happened to trigger discovery.
	p, err := oidc.NewProvider(context.WithoutCancel(ctx), v.Issuer)
	if err != nil {
		return nil, fmt.Errorf("discovering %s: %w", v.Issuer, err)
	}
	v.verifier = p.Verifier(&oidc.Config{ClientID: v.Audience})
	return v.verifier, nil
}

// Verify returns the token's claims if it may deploy.
func (v *Verifier) Verify(ctx context.Context, raw string) (*CIClaims, error) {
	ver, err := v.get(ctx)
	if err != nil {
		return nil, err
	}
	tok, err := ver.Verify(ctx, raw)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrUnauthorized, err)
	}
	var c CIClaims
	if err := tok.Claims(&c); err != nil {
		return nil, fmt.Errorf("%w: claims: %v", ErrUnauthorized, err)
	}
	if want := "refs/heads/" + v.Branch; c.Ref != want {
		return nil, fmt.Errorf("%w: only pushes to %s deploy (this is %s)", ErrUnauthorized, v.Branch, c.Ref)
	}
	owner, name, ok := strings.Cut(c.Repository, "/")
	if !ok || name == "" || owner != c.RepositoryOwner {
		return nil, fmt.Errorf("%w: malformed repository claim %q", ErrUnauthorized, c.Repository)
	}
	if !v.Tenants[owner] {
		return nil, fmt.Errorf("%w: %s is not a family cluster tenant", ErrUnauthorized, owner)
	}
	if len(c.SHA) < 7 {
		return nil, fmt.Errorf("%w: no sha claim", ErrUnauthorized)
	}
	return &c, nil
}
