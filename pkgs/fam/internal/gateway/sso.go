package gateway

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"html"
	"html/template"
	"log/slog"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

// Identity is a signed-in person as tenant apps see them.
type Identity struct {
	User   string   `json:"user"`
	Email  string   `json:"email,omitempty"`
	Name   string   `json:"name,omitempty"`
	Groups []string `json:"groups,omitempty"`
}

const (
	ssoCookie     = "fam_sso"   // on famd's own host: "signed in to the family cluster"
	loginCookie   = "fam_login" // on famd's own host: one login in flight
	sessionCookie = "__fam"     // on an app's host: that app's session
	ssoTTL        = 7 * 24 * time.Hour
	sessionTTL    = 12 * time.Hour
	ticketTTL     = 2 * time.Minute
)

// SSO signs people in with Authentik (OIDC, a public client with PKCE: no
// client secret anywhere) and hands each app its own session.
//
// The Authentik round trip happens on famd's host only, so a tenant app never
// sees an Authentik cookie or token: it gets a short-lived ticket, which the
// gateway (not the app) trades for a session cookie scoped to that app's
// host. A tenant app can therefore only ever replay sessions for itself.
type SSO struct {
	Keys       *Keys
	PublicURL  string // famd's public URL, e.g. https://fam.apps.nel.family
	Issuer     string // Authentik's issuer for the fam application
	ClientID   string
	LoginGroup string // Authentik group required to sign in at all
	Apps       *Apps
	Secure     bool // Secure cookies (false only for plain-HTTP tests)
	Log        *slog.Logger

	once     sync.Mutex
	provider *oidc.Provider
}

func (s *SSO) Routes(mux *http.ServeMux) {
	mux.HandleFunc("GET /auth/login", s.login)
	mux.HandleFunc("GET /auth/callback", s.callback)
	mux.HandleFunc("GET /auth/logout", s.logout)
	mux.HandleFunc("GET /{$}", s.home)
	mux.HandleFunc("GET /.well-known/jwks.json", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(s.Keys.JWKS())
	})
	mux.HandleFunc("GET /.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		// For Forgejo, which checks famd-signed JWTs against these keys.
		writeJSON(w, map[string]any{
			"issuer":                                s.Keys.Issuer,
			"jwks_uri":                              s.PublicURL + "/.well-known/jwks.json",
			"id_token_signing_alg_values_supported": []string{"ES256"},
			"response_types_supported":              []string{"code"},
			"subject_types_supported":               []string{"public"},
		})
	})
}

func (s *SSO) oauth(ctx context.Context) (*oauth2.Config, *oidc.IDTokenVerifier, error) {
	s.once.Lock()
	defer s.once.Unlock()
	if s.provider == nil {
		p, err := oidc.NewProvider(context.WithoutCancel(ctx), s.Issuer)
		if err != nil {
			return nil, nil, fmt.Errorf("Authentik is unreachable: %w", err)
		}
		s.provider = p
	}
	cfg := &oauth2.Config{
		ClientID:    s.ClientID,
		Endpoint:    s.provider.Endpoint(),
		RedirectURL: s.PublicURL + "/auth/callback",
		Scopes:      []string{oidc.ScopeOpenID, "profile", "email"},
	}
	return cfg, s.provider.Verifier(&oidc.Config{ClientID: s.ClientID}), nil
}

// Signed returns who is signed in to famd itself (its own host), if anyone.
func (s *SSO) Signed(r *http.Request) *Identity {
	c, err := r.Cookie(ssoCookie)
	if err != nil {
		return nil
	}
	var id Identity
	if _, err := s.Keys.Verify(c.Value, "sso", s.PublicURL, &id); err != nil || id.User == "" {
		return nil
	}
	return &id
}

// LoginURL sends a browser through sign-in and back to rd.
func (s *SSO) LoginURL(rd string) string {
	return s.PublicURL + "/auth/login?rd=" + url.QueryEscape(rd)
}

func (s *SSO) login(w http.ResponseWriter, r *http.Request) {
	rd := r.URL.Query().Get("rd")
	if _, err := s.checkReturn(rd); err != nil {
		page(w, http.StatusBadRequest, "Can't sign in", err.Error())
		return
	}
	if id := s.Signed(r); id != nil {
		s.complete(w, r, id, rd)
		return
	}
	cfg, _, err := s.oauth(r.Context())
	if err != nil {
		page(w, http.StatusBadGateway, "Sign-in is unavailable", err.Error())
		return
	}
	verifier := oauth2.GenerateVerifier()
	state, nonce := random(), random()
	st, err := s.Keys.Sign("login", "", []string{s.PublicURL}, 10*time.Minute, map[string]any{
		"verifier": verifier, "state": state, "nonce": nonce, "rd": rd,
	})
	if err != nil {
		page(w, http.StatusInternalServerError, "Can't sign in", err.Error())
		return
	}
	http.SetCookie(w, s.cookie(loginCookie, st, "/auth/", 10*time.Minute))
	http.Redirect(w, r, cfg.AuthCodeURL(state, oauth2.S256ChallengeOption(verifier), oidc.Nonce(nonce)), http.StatusFound)
}

func (s *SSO) callback(w http.ResponseWriter, r *http.Request) {
	c, err := r.Cookie(loginCookie)
	if err != nil {
		page(w, http.StatusBadRequest, "Sign-in expired", "Start again from the page you were visiting.")
		return
	}
	// Tagged: go-jose decodes claims case-sensitively.
	var st struct {
		Verifier string `json:"verifier"`
		State    string `json:"state"`
		Nonce    string `json:"nonce"`
		Rd       string `json:"rd"`
	}
	if _, err := s.Keys.Verify(c.Value, "login", s.PublicURL, &st); err != nil || st.State != r.URL.Query().Get("state") {
		page(w, http.StatusBadRequest, "Sign-in expired", "Start again from the page you were visiting.")
		return
	}
	http.SetCookie(w, s.cookie(loginCookie, "", "/auth/", -1))
	if e := r.URL.Query().Get("error"); e != "" {
		page(w, http.StatusForbidden, "Sign-in was refused", e+": "+r.URL.Query().Get("error_description"))
		return
	}
	cfg, verify, err := s.oauth(r.Context())
	if err != nil {
		page(w, http.StatusBadGateway, "Sign-in is unavailable", err.Error())
		return
	}
	tok, err := cfg.Exchange(r.Context(), r.URL.Query().Get("code"), oauth2.VerifierOption(st.Verifier))
	if err != nil {
		page(w, http.StatusBadGateway, "Sign-in failed", err.Error())
		return
	}
	raw, _ := tok.Extra("id_token").(string)
	idt, err := verify.Verify(r.Context(), raw)
	if err != nil || idt.Nonce != st.Nonce {
		page(w, http.StatusBadGateway, "Sign-in failed", "Authentik's answer did not check out.")
		return
	}
	var cl struct {
		Username string   `json:"preferred_username"`
		Email    string   `json:"email"`
		Name     string   `json:"name"`
		Groups   []string `json:"groups"`
	}
	if err := idt.Claims(&cl); err != nil || cl.Username == "" {
		page(w, http.StatusBadGateway, "Sign-in failed", "Authentik sent no username.")
		return
	}
	if s.LoginGroup != "" && !slices.Contains(cl.Groups, s.LoginGroup) {
		page(w, http.StatusForbidden, "Not a family app user",
			fmt.Sprintf("%s isn't in the %s group in Authentik, so can't sign in to family apps.", cl.Username, s.LoginGroup))
		return
	}
	id := &Identity{User: cl.Username, Email: cl.Email, Name: cl.Name, Groups: cl.Groups}
	sso, err := s.Keys.Sign("sso", id.User, []string{s.PublicURL}, ssoTTL, id)
	if err != nil {
		page(w, http.StatusInternalServerError, "Can't sign in", err.Error())
		return
	}
	http.SetCookie(w, s.cookie(ssoCookie, sso, "/", ssoTTL))
	s.Log.Info("signed in", "user", id.User)
	s.complete(w, r, id, st.Rd)
}

func (s *SSO) logout(w http.ResponseWriter, r *http.Request) {
	http.SetCookie(w, s.cookie(ssoCookie, "", "/", -1))
	page(w, http.StatusOK, "Signed out", "You're signed out of family apps. Each app's own session ends when you sign out there, or within 12 hours.")
}

// complete sends a signed-in browser on: to famd itself, or to an app with
// a ticket that app's gateway trades for its session.
func (s *SSO) complete(w http.ResponseWriter, r *http.Request, id *Identity, rd string) {
	u, err := s.checkReturn(rd)
	if err != nil {
		page(w, http.StatusBadRequest, "Can't sign in", err.Error())
		return
	}
	pub, _ := url.Parse(s.PublicURL)
	if u.Host == pub.Host {
		http.Redirect(w, r, rd, http.StatusFound)
		return
	}
	t, err := s.Keys.Sign("ticket", id.User, []string{u.Host}, ticketTTL, id)
	if err != nil {
		page(w, http.StatusInternalServerError, "Can't sign in", err.Error())
		return
	}
	back := u.EscapedPath()
	if u.RawQuery != "" {
		back += "?" + u.RawQuery
	}
	cb := fmt.Sprintf("%s://%s/.fam/callback?ticket=%s&rd=%s", u.Scheme, u.Host, url.QueryEscape(t), url.QueryEscape(back))
	http.Redirect(w, r, cb, http.StatusFound)
}

// checkReturn allows returning only to famd itself or to an app it serves,
// so the login can't be used to bounce tickets elsewhere.
func (s *SSO) checkReturn(rd string) (*url.URL, error) {
	u, err := url.Parse(rd)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" {
		return nil, fmt.Errorf("not a page to return to: %q", rd)
	}
	if pub, _ := url.Parse(s.PublicURL); u.Host == pub.Host {
		return u, nil
	}
	if s.Apps.Lookup(u.Host) == nil {
		return nil, fmt.Errorf("%s is not a family app", u.Host)
	}
	if s.Secure && u.Scheme != "https" {
		return nil, fmt.Errorf("family apps are only signed in to over https")
	}
	return u, nil
}

func (s *SSO) cookie(name, value, path string, ttl time.Duration) *http.Cookie {
	c := &http.Cookie{Name: name, Value: value, Path: path, HttpOnly: true, Secure: s.Secure, SameSite: http.SameSiteLaxMode}
	if ttl < 0 {
		c.MaxAge = -1
	} else {
		c.MaxAge = int(ttl.Seconds())
	}
	return c
}

func random() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// home is famd's own front page: who you are, and where to go next.
func (s *SSO) home(w http.ResponseWriter, r *http.Request) {
	id := s.Signed(r)
	if id == nil {
		http.Redirect(w, r, s.LoginURL(s.PublicURL+"/"), http.StatusFound)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_ = homePage.Execute(w, map[string]string{"User": id.User, "Server": s.PublicURL})
}

var homePage = template.Must(template.New("home").Parse(`<!doctype html><meta charset=utf-8>
<meta name=viewport content="width=device-width"><title>Family cluster</title>
<body style="font:16px/1.6 system-ui;max-width:38em;margin:4em auto;padding:0 1em">
<h1>Family cluster</h1>
<p>Signed in as <b>{{.User}}</b>. <a href="/auth/logout">Sign out</a></p>
<p>Host your own apps and websites here: write the code (or have an AI agent write it), push it, and it's live.</p>
<p style="font-size:1.15em"><a href="/docs/start"><b>Start here: your first app →</b></a></p>
<p><a href="/docs">All the documentation</a></p>
<h2 style="font-size:1.1em">Quick links</h2>
<ul>
<li>The <code>fam</code> tool: <code>curl -fsSL {{.Server}}/install.sh | sh</code> on a Mac or Linux;
on Windows, <a href="/download/fam-windows-amd64.exe">fam-windows-amd64.exe</a> (or <a href="/download/fam-windows-arm64.exe">arm64</a>)</li>
<li>AI agents connect to <code>{{.Server}}/mcp</code> (<a href="/docs/agents">how</a>)</li>
</ul>`))

func page(w http.ResponseWriter, code int, title, msg string) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	fmt.Fprintf(w, `<!doctype html><meta name=viewport content="width=device-width"><title>%[1]s</title>
<body style="font:16px system-ui;max-width:36em;margin:4em auto;padding:0 1em"><h1>%[1]s</h1><p>%[2]s</p>`,
		html.EscapeString(title), html.EscapeString(msg))
}

func joinGroups(g []string) string { return strings.Join(g, ",") }
