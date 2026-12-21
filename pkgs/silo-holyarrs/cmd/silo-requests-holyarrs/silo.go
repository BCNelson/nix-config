package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

// silo finds the OIDC subject a Silo account signs in with, which is how
// HolyArrs knows the same person: both sign people in through one identity
// provider that gives each person one subject in every app (authentik's
// user_uuid). Silo hands request plugins only the account id, so this reads
// the account's identities with an admin key. The admin:users scope does not
// cover that route, so the key is a full admin one; a Silo plugin already
// runs as Silo's own user, unsandboxed, so it adds little.
type silo struct {
	base, key, issuer string
	http              *http.Client
	now               func() time.Time

	mu    sync.Mutex
	cache map[int64]subjectEntry
}

type subjectEntry struct {
	sub string
	at  time.Time
}

// A found subject never changes for an account; nothing found is looked up
// again soon, so a person who signs in through the provider for the first
// time is not refused for long.
const (
	foundFor   = time.Hour
	missingFor = time.Minute
)

func newSilo(base, key, issuer string) *silo {
	return &silo{
		base: strings.TrimRight(base, "/"), key: key, issuer: issuer,
		http: &http.Client{Timeout: 15 * time.Second}, now: time.Now,
		cache: map[int64]subjectEntry{},
	}
}

// subject is the OIDC subject of Silo account id at the configured issuer,
// or "" when it has none.
func (s *silo) subject(ctx context.Context, id int64) (string, error) {
	if s == nil || s.key == "" || s.issuer == "" {
		return "", fmt.Errorf("set Silo's address, admin API key and the OIDC issuer in this plugin's settings")
	}
	now := s.now()
	s.mu.Lock()
	e, ok := s.cache[id]
	s.mu.Unlock()
	if ok && (e.sub != "" && now.Sub(e.at) < foundFor || e.sub == "" && now.Sub(e.at) < missingFor) {
		return e.sub, nil
	}
	sub, err := s.lookup(ctx, id)
	if err != nil {
		return "", err
	}
	s.mu.Lock()
	s.cache[id] = subjectEntry{sub, now}
	s.mu.Unlock()
	return sub, nil
}

func (s *silo) lookup(ctx context.Context, id int64) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.base+"/api/v2/admin/users/"+strconv.FormatInt(id, 10)+"/identities", nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+s.key)
	req.Header.Set("Accept", "application/json")
	resp, err := s.http.Do(req)
	if err != nil {
		return "", fmt.Errorf("Silo identities: %w", err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", fmt.Errorf("Silo identities: %w", err)
	}
	if resp.StatusCode == http.StatusNotFound {
		return "", nil
	}
	if resp.StatusCode/100 != 2 {
		return "", fmt.Errorf("Silo identities: status %d", resp.StatusCode)
	}
	var out struct {
		Items []struct {
			ExternalSubject string `json:"external_subject"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &out); err != nil {
		return "", fmt.Errorf("Silo identities: %w", err)
	}
	// external_subject is "<issuer>|<sub>" for OIDC.
	for _, it := range out.Items {
		iss, sub, ok := strings.Cut(it.ExternalSubject, "|")
		if ok && strings.TrimRight(iss, "/") == strings.TrimRight(s.issuer, "/") && sub != "" {
			return sub, nil
		}
	}
	return "", nil
}
