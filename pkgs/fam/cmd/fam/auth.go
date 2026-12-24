package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

const clientID = "fam-cli"

// session is what `fam login` keeps, per server, in the user's config dir
// (mode 0600). The refresh token lasts 30 days; after that, sign in again.
type session struct {
	Server       string    `json:"server"`
	AccessToken  string    `json:"access_token"`
	RefreshToken string    `json:"refresh_token"`
	Expires      time.Time `json:"expires"`
}

func sessionPath(server string) (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	u, err := url.Parse(server)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("bad server URL %q", server)
	}
	return filepath.Join(dir, "fam", strings.ReplaceAll(u.Host, ":", "_")+".json"), nil
}

func loadSession(server string) (*session, error) {
	p, err := sessionPath(server)
	if err != nil {
		return nil, err
	}
	b, err := os.ReadFile(p)
	if errors.Is(err, os.ErrNotExist) {
		return nil, errNotSignedIn
	}
	if err != nil {
		return nil, err
	}
	var s session
	if err := json.Unmarshal(b, &s); err != nil {
		return nil, errNotSignedIn
	}
	return &s, nil
}

var errNotSignedIn = errors.New("not signed in: run `fam login`")

func (s *session) save() error {
	p, err := sessionPath(s.Server)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	b, _ := json.MarshalIndent(s, "", "  ")
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

type tokenResponse struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int    `json:"expires_in"`
	Error        string `json:"error"`
	Description  string `json:"error_description"`
}

func exchange(server string, form url.Values) (*session, error) {
	resp, err := http.PostForm(server+"/oauth/token", form)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var t tokenResponse
	if err := json.NewDecoder(resp.Body).Decode(&t); err != nil {
		return nil, fmt.Errorf("token endpoint: %s", resp.Status)
	}
	if t.Error != "" || t.AccessToken == "" {
		return nil, fmt.Errorf("%s %s", t.Error, t.Description)
	}
	return &session{Server: server, AccessToken: t.AccessToken, RefreshToken: t.RefreshToken,
		Expires: time.Now().Add(time.Duration(t.ExpiresIn) * time.Second)}, nil
}

// token returns a current access token, refreshing it when needed.
func token(server string) (string, error) {
	s, err := loadSession(server)
	if err != nil {
		return "", err
	}
	if time.Until(s.Expires) > time.Minute {
		return s.AccessToken, nil
	}
	ns, err := exchange(server, url.Values{"grant_type": {"refresh_token"}, "refresh_token": {s.RefreshToken}, "client_id": {clientID}})
	if err != nil {
		return "", fmt.Errorf("your sign-in has expired (%v): run `fam login`", err)
	}
	if err := ns.save(); err != nil {
		return "", err
	}
	return ns.AccessToken, nil
}

// cmdLogin is OAuth with PKCE through the browser, back to a one-shot
// listener on 127.0.0.1 (RFC 8252).
func cmdLogin(g globals) error {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer ln.Close()
	redirect := fmt.Sprintf("http://%s/callback", ln.Addr())
	verifier := randomString()
	sum := sha256.Sum256([]byte(verifier))
	state := randomString()
	q := url.Values{
		"client_id": {clientID}, "redirect_uri": {redirect}, "response_type": {"code"}, "state": {state},
		"code_challenge": {base64.RawURLEncoding.EncodeToString(sum[:])}, "code_challenge_method": {"S256"},
	}
	authURL := g.server + "/oauth/authorize?" + q.Encode()

	type result struct {
		code string
		err  error
	}
	got := make(chan result, 1)
	srv := &http.Server{ReadHeaderTimeout: 10 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/callback" {
			http.NotFound(w, r)
			return
		}
		v := r.URL.Query()
		res := result{code: v.Get("code")}
		switch {
		case v.Get("state") != state:
			res.err = errors.New("the sign-in answer didn't match this login (state): try again")
		case v.Get("error") != "":
			res.err = fmt.Errorf("%s: %s", v.Get("error"), v.Get("error_description"))
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		if res.err != nil {
			fmt.Fprintf(w, "<p>Sign-in failed: %s</p>", htmlEscape(res.err.Error()))
		} else {
			fmt.Fprint(w, `<body style="font:16px system-ui;margin:4em auto;max-width:30em"><h1>Signed in</h1><p>You can close this tab and go back to the terminal.</p>`)
		}
		select {
		case got <- res:
		default:
		}
	})}
	go func() { _ = srv.Serve(ln) }()
	defer srv.Shutdown(context.Background())

	fmt.Println("Opening your browser to sign in. If it doesn't open, visit:")
	fmt.Println("  " + authURL)
	_ = openBrowser(authURL)

	var res result
	select {
	case res = <-got:
	case <-time.After(10 * time.Minute):
		return errors.New("gave up waiting for the browser")
	}
	if res.err != nil {
		return res.err
	}
	s, err := exchange(g.server, url.Values{"grant_type": {"authorization_code"}, "code": {res.code},
		"client_id": {clientID}, "redirect_uri": {redirect}, "code_verifier": {verifier}})
	if err != nil {
		return err
	}
	if err := s.save(); err != nil {
		return err
	}
	var me meInfo
	if err := api(g, "GET", "/v1/me", nil, &me); err != nil {
		return err
	}
	fmt.Printf("Signed in as %s.\n", me.User)
	if len(me.Tenants) == 0 {
		fmt.Println("You aren't in a tenant yet, so there's nothing to deploy to: ask Bradley to add you.")
	}
	return nil
}

func cmdLogout(g globals) error {
	p, err := sessionPath(g.server)
	if err != nil {
		return err
	}
	if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	fmt.Println("Signed out.")
	return nil
}

func openBrowser(u string) error {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("open", u)
	case "windows":
		cmd = exec.Command("rundll32", "url.dll,FileProtocolHandler", u)
	default:
		cmd = exec.Command("xdg-open", u)
		if inWSL() {
			// WSL rarely has a Linux browser; Windows' opens the page, and
			// reaches fam's 127.0.0.1 callback (WSL forwards localhost).
			cmd = exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", u)
			if p, err := exec.LookPath("wslview"); err == nil {
				cmd = exec.Command(p, u)
			}
		}
	}
	cmd.Stdout, cmd.Stderr = io.Discard, io.Discard
	return cmd.Start()
}

func inWSL() bool {
	if os.Getenv("WSL_DISTRO_NAME") != "" {
		return true
	}
	_, err := os.Stat("/proc/sys/fs/binfmt_misc/WSLInterop")
	return err == nil
}

func randomString() string {
	b := make([]byte, 32)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func htmlEscape(s string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", `"`, "&quot;").Replace(s)
}
