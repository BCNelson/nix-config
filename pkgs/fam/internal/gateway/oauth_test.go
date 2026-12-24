package gateway

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

func oauthServer(t *testing.T) (*OAuth, *http.ServeMux, *http.Cookie) {
	s := setup(t)
	o := &OAuth{SSO: s}
	mux := http.NewServeMux()
	o.Routes(mux)
	tok, err := s.Keys.Sign("sso", "alex", []string{s.PublicURL}, time.Hour, &Identity{User: "alex", Groups: []string{"fam-users"}})
	if err != nil {
		t.Fatal(err)
	}
	return o, mux, &http.Cookie{Name: ssoCookie, Value: tok}
}

func do(mux *http.ServeMux, r *http.Request, cookies ...*http.Cookie) *httptest.ResponseRecorder {
	for _, c := range cookies {
		r.AddCookie(c)
	}
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, r)
	return w
}

func form(path string, v url.Values) *http.Request {
	r := httptest.NewRequest("POST", path, strings.NewReader(v.Encode()))
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	return r
}

func TestOAuthFlow(t *testing.T) {
	o, mux, sso := oauthServer(t)

	// An MCP client registers itself...
	w := do(mux, httptest.NewRequest("POST", "/oauth/register",
		strings.NewReader(`{"client_name":"Claude","redirect_uris":["http://127.0.0.1:3334/callback"]}`)))
	if w.Code != http.StatusCreated {
		t.Fatal(w.Code, w.Body.String())
	}
	var reg struct {
		ClientID string `json:"client_id"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &reg)

	// ...but can't use a redirect it didn't register.
	verifier := "a-long-random-verifier-string-0123456789"
	sum := sha256.Sum256([]byte(verifier))
	q := url.Values{"client_id": {reg.ClientID}, "response_type": {"code"}, "code_challenge_method": {"S256"},
		"code_challenge": {base64.RawURLEncoding.EncodeToString(sum[:])}, "state": {"st"}}
	q.Set("redirect_uri", "https://evil.test/callback")
	if w := do(mux, httptest.NewRequest("GET", "/oauth/authorize?"+q.Encode(), nil), sso); w.Code != http.StatusBadRequest {
		t.Fatalf("unregistered redirect: %d", w.Code)
	}
	// A loopback port may change, its path may not.
	q.Set("redirect_uri", "http://127.0.0.1:4444/callback")

	// Signed out: off to sign in first.
	if w := do(mux, httptest.NewRequest("GET", "/oauth/authorize?"+q.Encode(), nil)); w.Code != http.StatusFound ||
		!strings.Contains(w.Header().Get("Location"), "/auth/login") {
		t.Fatalf("signed out: %d %s", w.Code, w.Header().Get("Location"))
	}
	w = do(mux, httptest.NewRequest("GET", "/oauth/authorize?"+q.Encode(), nil), sso)
	if w.Code != 200 || !strings.Contains(w.Body.String(), "Let Claude act as you?") {
		t.Fatal(w.Code, w.Body.String())
	}
	req := between(w.Body.String(), `name=req value="`, `"`)

	// Someone else's session can't approve alex's request.
	other, _ := o.SSO.Keys.Sign("sso", "eve", []string{o.SSO.PublicURL}, time.Hour, &Identity{User: "eve"})
	if w := do(mux, form("/oauth/authorize", url.Values{"req": {req}, "decision": {"allow"}}), &http.Cookie{Name: ssoCookie, Value: other}); w.Code != http.StatusBadRequest {
		t.Fatalf("eve approved alex's request: %d", w.Code)
	}
	w = do(mux, form("/oauth/authorize", url.Values{"req": {req}, "decision": {"allow"}}), sso)
	loc, _ := url.Parse(w.Header().Get("Location"))
	if w.Code != http.StatusFound || loc.Host != "127.0.0.1:4444" || loc.Query().Get("state") != "st" {
		t.Fatalf("approve: %d %s", w.Code, loc)
	}
	code := loc.Query().Get("code")

	exchange := func(v url.Values) (*httptest.ResponseRecorder, map[string]any) {
		w := do(mux, form("/oauth/token", v))
		var m map[string]any
		_ = json.Unmarshal(w.Body.Bytes(), &m)
		return w, m
	}
	base := url.Values{"grant_type": {"authorization_code"}, "code": {code}, "client_id": {reg.ClientID},
		"redirect_uri": {"http://127.0.0.1:4444/callback"}}
	bad := url.Values{}
	for k, v := range base {
		bad[k] = v
	}
	bad.Set("code_verifier", "wrong")
	if w, _ := exchange(bad); w.Code != http.StatusBadRequest {
		t.Fatalf("wrong verifier: %d", w.Code)
	}
	// The failed attempt spent the code: codes are single-use, even then.
	base.Set("code_verifier", verifier)
	if w, _ := exchange(base); w.Code != http.StatusBadRequest {
		t.Fatalf("a code must not be usable after a failed exchange: %d", w.Code)
	}

	// A fresh code, used properly.
	w = do(mux, httptest.NewRequest("GET", "/oauth/authorize?"+q.Encode(), nil), sso)
	req = between(w.Body.String(), `name=req value="`, `"`)
	w = do(mux, form("/oauth/authorize", url.Values{"req": {req}, "decision": {"allow"}}), sso)
	loc, _ = url.Parse(w.Header().Get("Location"))
	base.Set("code", loc.Query().Get("code"))
	w, tok := exchange(base)
	if w.Code != 200 {
		t.Fatal(w.Code, w.Body.String())
	}
	if w, _ := exchange(base); w.Code != http.StatusBadRequest {
		t.Fatalf("code reused: %d", w.Code)
	}
	g, _, err := o.VerifyAccess(tok["access_token"].(string))
	if err != nil || g.User != "alex" || g.Client != reg.ClientID {
		t.Fatalf("access token: %v %+v", err, g)
	}
	if _, _, err := o.VerifyAccess(tok["refresh_token"].(string)); err == nil {
		t.Fatal("a refresh token must not work as an access token")
	}
	w, tok2 := exchange(url.Values{"grant_type": {"refresh_token"}, "refresh_token": {tok["refresh_token"].(string)}, "client_id": {reg.ClientID}})
	if w.Code != 200 || tok2["access_token"] == "" {
		t.Fatal(w.Code, w.Body.String())
	}
	if w, _ := exchange(url.Values{"grant_type": {"refresh_token"}, "refresh_token": {tok["refresh_token"].(string)}, "client_id": {CLIClientID}}); w.Code != http.StatusBadRequest {
		t.Fatalf("refresh with another client: %d", w.Code)
	}
}

func TestCLIClientLoopbackOnly(t *testing.T) {
	_, mux, sso := oauthServer(t)
	for redirect, ok := range map[string]bool{
		"http://127.0.0.1:5000/callback": true,
		"http://localhost:5000/callback": true,
		"http://127.0.0.1:5000/other":    false,
		"https://evil.test/callback":     false,
	} {
		q := url.Values{"client_id": {CLIClientID}, "redirect_uri": {redirect}, "response_type": {"code"},
			"code_challenge_method": {"S256"}, "code_challenge": {"x"}}
		w := do(mux, httptest.NewRequest("GET", "/oauth/authorize?"+q.Encode(), nil), sso)
		if (w.Code == 200) != ok {
			t.Errorf("%s: %d", redirect, w.Code)
		}
	}
}

func between(s, a, b string) string {
	i := strings.Index(s, a)
	if i < 0 {
		return ""
	}
	s = s[i+len(a):]
	j := strings.Index(s, b)
	if j < 0 {
		return ""
	}
	return s[:j]
}
