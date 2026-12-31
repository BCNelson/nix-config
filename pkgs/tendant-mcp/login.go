package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"time"
)

// callbackPath must match the loopback entry in tendant's
// auth.native_redirect_uris (any port is accepted there).
const callbackPath = "/tendant-mcp/callback"

func randomToken() string {
	b := make([]byte, 32)
	rand.Read(b) // never fails (crypto/rand)
	return base64.RawURLEncoding.EncodeToString(b)
}

func openBrowser(u string) {
	fmt.Fprintf(os.Stderr, "Sign in to tendant in your browser. If it doesn't open, go to:\n%s\n", u)
	if cmd := exec.Command("xdg-open", u); cmd.Start() == nil {
		go cmd.Wait()
	}
}

// login runs tendant's native sign-in: the browser signs in and is sent back
// to a one-shot loopback listener with a code, which is exchanged (PKCE) for a
// session token.
func (c *client) login(ctx context.Context, open func(string)) (*session, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	verifier, state := randomToken(), randomToken()

	type result struct {
		code string
		err  error
	}
	done := make(chan result, 1)
	mux := http.NewServeMux()
	mux.HandleFunc("GET "+callbackPath, func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		// Not ours: keep waiting for the real one.
		if subtle.ConstantTimeCompare([]byte(q.Get("state")), []byte(state)) != 1 {
			http.Error(w, "unexpected sign-in", http.StatusBadRequest)
			return
		}
		res := result{code: q.Get("code")}
		if res.code == "" {
			res.err = fmt.Errorf("sign-in failed: %q %q", q.Get("error"), q.Get("error_description"))
			http.Error(w, "Sign-in failed. See the terminal.", http.StatusBadRequest)
		} else {
			fmt.Fprintln(w, "Done. You can close this tab.")
		}
		select {
		case done <- res:
		default:
		}
	})
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go srv.Serve(l)
	defer func() {
		// Let the browser get its answer first.
		sctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		srv.Shutdown(sctx)
	}()

	challenge := sha256.Sum256([]byte(verifier))
	host, _ := os.Hostname()
	open(c.url + "/auth/oidc/start?" + url.Values{
		"client":                {"native"},
		"redirect_uri":          {"http://" + l.Addr().String() + callbackPath},
		"code_challenge":        {base64.RawURLEncoding.EncodeToString(challenge[:])},
		"code_challenge_method": {"S256"},
		"state":                 {state},
		"device_name":           {"tendant-mcp on " + host},
	}.Encode())

	var res result
	select {
	case res = <-done:
	case <-ctx.Done():
		return nil, errors.New("gave up waiting for the sign-in")
	}
	if res.err != nil {
		return nil, res.err
	}
	status, body, err := c.post(ctx, "/auth/native/exchange", "", map[string]string{"code": res.code, "code_verifier": verifier})
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("exchanging the sign-in code: HTTP %d", status)
	}
	var r struct {
		Token     string    `json:"token"`
		ExpiresAt time.Time `json:"expiresAt"`
		User      struct {
			DisplayName string `json:"displayName"`
		} `json:"user"`
	}
	if err := json.Unmarshal(body, &r); err != nil {
		return nil, err
	}
	if r.Token == "" {
		return nil, errors.New("tendant returned no session token")
	}
	s := &session{URL: c.url, Token: r.Token, Name: r.User.DisplayName, ExpiresAt: r.ExpiresAt}
	return s, c.saveSession(s)
}
