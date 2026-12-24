package gateway

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html"
	"net/http"
	"net/url"
	"slices"
	"sync"
	"time"
)

// OAuth is famd's OAuth 2.1 authorization server, for the MCP server and the
// fam CLI. People sign in with Authentik (SSO above); famd then issues its
// own tokens, for itself only.
//
// It keeps nothing on disk: a registered client's id is a signed record of
// its redirect URIs, codes and tokens are signed too. Codes are single-use
// (remembered until they expire). Access tokens last an hour; refresh
// tokens 30 days, after which the person signs in again (and their groups
// are read afresh).
type OAuth struct {
	SSO *SSO

	mu   sync.Mutex
	used map[string]time.Time
}

const (
	CLIClientID = "fam-cli"
	accessTTL   = time.Hour
	refreshTTL  = 30 * 24 * time.Hour
	codeTTL     = 2 * time.Minute
)

type client struct {
	Name         string   `json:"name"`
	RedirectURIs []string `json:"redirect_uris"`
}

// Grant is what a token speaks for.
type Grant struct {
	Identity
	Client string `json:"client"`
}

func (o *OAuth) Routes(mux *http.ServeMux) {
	mux.HandleFunc("GET /.well-known/oauth-authorization-server", o.metadata)
	mux.HandleFunc("POST /oauth/register", o.register)
	mux.HandleFunc("GET /oauth/authorize", o.authorize)
	mux.HandleFunc("POST /oauth/authorize", o.approve)
	mux.HandleFunc("POST /oauth/token", o.token)
}

func (o *OAuth) base() string { return o.SSO.PublicURL }

func (o *OAuth) metadata(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, map[string]any{
		"issuer":                                o.base(),
		"authorization_endpoint":                o.base() + "/oauth/authorize",
		"token_endpoint":                        o.base() + "/oauth/token",
		"registration_endpoint":                 o.base() + "/oauth/register",
		"response_types_supported":              []string{"code"},
		"grant_types_supported":                 []string{"authorization_code", "refresh_token"},
		"code_challenge_methods_supported":      []string{"S256"},
		"token_endpoint_auth_methods_supported": []string{"none"},
		"scopes_supported":                      []string{"fam"},
	})
}

// register is dynamic client registration (RFC 7591), public clients only.
func (o *OAuth) register(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ClientName   string   `json:"client_name"`
		RedirectURIs []string `json:"redirect_uris"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&req); err != nil || len(req.RedirectURIs) == 0 || len(req.RedirectURIs) > 10 {
		oauthError(w, http.StatusBadRequest, "invalid_client_metadata", "redirect_uris are required")
		return
	}
	for _, u := range req.RedirectURIs {
		p, err := url.Parse(u)
		if err != nil || p.Fragment != "" || (p.Scheme == "http" && !loopback(p.Hostname())) || p.Scheme == "" || p.Scheme == "javascript" || p.Scheme == "data" {
			oauthError(w, http.StatusBadRequest, "invalid_redirect_uri", "redirect URIs must be https, a loopback http URL or an app scheme: "+u)
			return
		}
	}
	name := req.ClientName
	if name == "" {
		name = "an MCP client"
	}
	id, err := o.SSO.Keys.Sign("client", "", []string{o.base()}, 10*365*24*time.Hour, client{Name: name, RedirectURIs: req.RedirectURIs})
	if err != nil {
		oauthError(w, http.StatusInternalServerError, "server_error", err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"client_id": id, "client_name": name, "redirect_uris": req.RedirectURIs,
		"token_endpoint_auth_method": "none", "grant_types": []string{"authorization_code", "refresh_token"},
		"response_types": []string{"code"},
	})
}

func (o *OAuth) client(id string) (*client, error) {
	if id == CLIClientID {
		return &client{Name: "the fam command-line tool"}, nil
	}
	var c client
	if _, err := o.SSO.Keys.Verify(id, "client", o.base(), &c); err != nil {
		return nil, fmt.Errorf("unknown client")
	}
	return &c, nil
}

func (c *client) allows(redirect string) bool {
	if c.RedirectURIs == nil {
		// The CLI: any loopback port (RFC 8252 7.3).
		u, err := url.Parse(redirect)
		return err == nil && u.Scheme == "http" && loopback(u.Hostname()) && u.Path == "/callback"
	}
	if slices.Contains(c.RedirectURIs, redirect) {
		return true
	}
	// Loopback redirects may change port between registration and use.
	u, err := url.Parse(redirect)
	if err != nil || !loopback(u.Hostname()) {
		return false
	}
	for _, reg := range c.RedirectURIs {
		if v, err := url.Parse(reg); err == nil && loopback(v.Hostname()) && v.Scheme == u.Scheme && v.Path == u.Path {
			return true
		}
	}
	return false
}

type authRequest struct {
	Client      string `json:"client"`
	Redirect    string `json:"redirect"`
	State       string `json:"state"`
	Challenge   string `json:"challenge"`
	ClientName  string `json:"client_name"`
	Fingerprint string `json:"fp"` // who was signed in when the page was shown
}

func (o *OAuth) authorize(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	c, err := o.client(q.Get("client_id"))
	if err != nil || !c.allows(q.Get("redirect_uri")) {
		// Never redirect to an unverified URI.
		page(w, http.StatusBadRequest, "Can't connect", "This app isn't registered for that address.")
		return
	}
	if q.Get("response_type") != "code" || q.Get("code_challenge_method") != "S256" || q.Get("code_challenge") == "" {
		redirectError(w, r, q.Get("redirect_uri"), q.Get("state"), "invalid_request", "authorization code with S256 PKCE is required")
		return
	}
	id := o.SSO.Signed(r)
	if id == nil {
		http.Redirect(w, r, o.SSO.LoginURL(o.base()+r.URL.RequestURI()), http.StatusFound)
		return
	}
	req := authRequest{Client: q.Get("client_id"), Redirect: q.Get("redirect_uri"), State: q.Get("state"),
		Challenge: q.Get("code_challenge"), ClientName: c.Name, Fingerprint: id.User}
	tok, err := o.SSO.Keys.Sign("authreq", id.User, []string{o.base()}, 10*time.Minute, req)
	if err != nil {
		page(w, http.StatusInternalServerError, "Can't connect", err.Error())
		return
	}
	target, _ := url.Parse(req.Redirect)
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Content-Security-Policy", "frame-ancestors 'none'")
	fmt.Fprintf(w, `<!doctype html><meta name=viewport content="width=device-width"><title>Connect to the family cluster</title>
<body style="font:16px system-ui;max-width:36em;margin:4em auto;padding:0 1em">
<h1>Let %[1]s act as you?</h1>
<p>Signed in as <b>%[2]s</b>. It will be able to see and manage your family cluster apps, as you.</p>
<p>It will send you back to <code>%[3]s</code>.</p>
<form method=post action="/oauth/authorize"><input type=hidden name=req value="%[4]s">
<button name=decision value=allow>Allow</button> <button name=decision value=deny>Deny</button></form>`,
		html.EscapeString(c.Name), html.EscapeString(id.User), html.EscapeString(target.Scheme+"://"+target.Host), html.EscapeString(tok))
}

func (o *OAuth) approve(w http.ResponseWriter, r *http.Request) {
	id := o.SSO.Signed(r)
	var req authRequest
	if id == nil {
		page(w, http.StatusBadRequest, "Sign-in expired", "Start again from the app.")
		return
	}
	if _, err := o.SSO.Keys.Verify(r.PostFormValue("req"), "authreq", o.base(), &req); err != nil || req.Fingerprint != id.User {
		page(w, http.StatusBadRequest, "That took too long", "Start again from the app.")
		return
	}
	if r.PostFormValue("decision") != "allow" {
		redirectError(w, r, req.Redirect, req.State, "access_denied", "you said no")
		return
	}
	code, err := o.SSO.Keys.Sign("code", id.User, []string{o.base()}, codeTTL, map[string]any{
		"grant": Grant{Identity: *id, Client: req.Client}, "redirect": req.Redirect, "challenge": req.Challenge,
	})
	if err != nil {
		page(w, http.StatusInternalServerError, "Can't connect", err.Error())
		return
	}
	u, _ := url.Parse(req.Redirect)
	v := u.Query()
	v.Set("code", code)
	if req.State != "" {
		v.Set("state", req.State)
	}
	v.Set("iss", o.base())
	u.RawQuery = v.Encode()
	http.Redirect(w, r, u.String(), http.StatusFound)
}

func (o *OAuth) token(w http.ResponseWriter, r *http.Request) {
	_ = r.ParseForm()
	var g Grant
	switch r.PostForm.Get("grant_type") {
	case "authorization_code":
		var c struct {
			Grant     Grant  `json:"grant"`
			Redirect  string `json:"redirect"`
			Challenge string `json:"challenge"`
		}
		raw := r.PostForm.Get("code")
		std, err := o.SSO.Keys.Verify(raw, "code", o.base(), &c)
		if err != nil || !o.once(raw, std.Expiry.Time()) {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "the code is invalid, used or expired")
			return
		}
		sum := sha256.Sum256([]byte(r.PostForm.Get("code_verifier")))
		if c.Grant.Client != r.PostForm.Get("client_id") || c.Redirect != r.PostForm.Get("redirect_uri") ||
			base64.RawURLEncoding.EncodeToString(sum[:]) != c.Challenge {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "client, redirect_uri or code_verifier don't match")
			return
		}
		g = c.Grant
	case "refresh_token":
		if _, err := o.SSO.Keys.Verify(r.PostForm.Get("refresh_token"), "refresh", o.base(), &g); err != nil ||
			g.Client != r.PostForm.Get("client_id") {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "the refresh token is invalid or expired: sign in again")
			return
		}
	default:
		oauthError(w, http.StatusBadRequest, "unsupported_grant_type", "")
		return
	}
	access, err := o.SSO.Keys.Sign("access", g.User, []string{o.base()}, accessTTL, &g)
	if err != nil {
		oauthError(w, http.StatusInternalServerError, "server_error", err.Error())
		return
	}
	refresh, err := o.SSO.Keys.Sign("refresh", g.User, []string{o.base()}, refreshTTL, &g)
	if err != nil {
		oauthError(w, http.StatusInternalServerError, "server_error", err.Error())
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, map[string]any{
		"access_token": access, "token_type": "Bearer", "expires_in": int(accessTTL.Seconds()),
		"refresh_token": refresh, "scope": "fam",
	})
}

// VerifyAccess checks a bearer token famd issued.
func (o *OAuth) VerifyAccess(raw string) (*Grant, time.Time, error) {
	var g Grant
	std, err := o.SSO.Keys.Verify(raw, "access", o.base(), &g)
	if err != nil {
		return nil, time.Time{}, err
	}
	return &g, std.Expiry.Time(), nil
}

func (o *OAuth) once(code string, exp time.Time) bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.used == nil {
		o.used = map[string]time.Time{}
	}
	now := time.Now()
	for k, t := range o.used {
		if t.Before(now) {
			delete(o.used, k)
		}
	}
	if _, seen := o.used[code]; seen {
		return false
	}
	o.used[code] = exp.Add(time.Minute)
	return true
}

func loopback(host string) bool {
	return host == "127.0.0.1" || host == "::1" || host == "localhost"
}

func oauthError(w http.ResponseWriter, code int, kind, desc string) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": kind, "error_description": desc})
}

func redirectError(w http.ResponseWriter, r *http.Request, redirect, state, kind, desc string) {
	u, err := url.Parse(redirect)
	if err != nil {
		page(w, http.StatusBadRequest, "Can't connect", desc)
		return
	}
	v := u.Query()
	v.Set("error", kind)
	v.Set("error_description", desc)
	if state != "" {
		v.Set("state", state)
	}
	u.RawQuery = v.Encode()
	http.Redirect(w, r, u.String(), http.StatusFound)
}
