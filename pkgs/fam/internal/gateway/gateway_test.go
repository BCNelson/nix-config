package gateway

import (
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"fam/internal/controller"
)

func setup(t *testing.T) *SSO {
	t.Helper()
	keys, err := LoadKeys(filepath.Join(t.TempDir(), "key.pem"), "https://fam.test")
	if err != nil {
		t.Fatal(err)
	}
	apps := &Apps{Domain: "apps.test"}
	mk := func(name string, auth controller.Auth) *controller.App {
		a := &controller.App{Name: name, Namespace: "t-bob", Tenant: "bob", Spec: controller.Spec{Image: "x", Auth: auth}}
		if err := a.Normalize("apps.test"); err != nil {
			t.Fatal(err)
		}
		return a
	}
	apps.Set(
		mk("pub", controller.Auth{}),
		mk("priv", controller.Auth{Mode: "required", Groups: []string{"fam-adults"}, PublicPaths: []string{"/hooks"}}),
	)
	return &SSO{Keys: keys, PublicURL: "https://fam.test", Apps: apps, Secure: true, Log: slog.New(slog.NewTextHandler(io.Discard, nil))}
}

func authz(s *SSO, host, uri string, cookies ...*http.Cookie) *httptest.ResponseRecorder {
	r := httptest.NewRequest("GET", "/v1/authz", nil)
	r.Header.Set("X-Forwarded-Host", host)
	r.Header.Set("X-Forwarded-Proto", "https")
	r.Header.Set("X-Forwarded-Uri", uri)
	r.Header.Set("Accept", "text/html")
	for _, c := range cookies {
		r.AddCookie(c)
	}
	w := httptest.NewRecorder()
	s.Authz(w, r)
	return w
}

func TestPublicAppAlwaysClearsIdentity(t *testing.T) {
	s := setup(t)
	w := authz(s, "pub-bob.apps.test", "/")
	if w.Code != 200 {
		t.Fatal(w.Code)
	}
	for _, h := range IdentityHeaders {
		if _, ok := w.Header()[h]; !ok {
			t.Errorf("%s must always be set (empty) so a forged one can't pass", h)
		}
	}
}

func TestRequiredFlow(t *testing.T) {
	s := setup(t)
	host := "priv-bob.apps.test"

	w := authz(s, host, "/photos?x=1")
	if w.Code != http.StatusFound || !strings.HasPrefix(w.Header().Get("Location"), "https://fam.test/auth/login?rd=") {
		t.Fatalf("anonymous should go to sign-in: %d %s", w.Code, w.Header().Get("Location"))
	}
	if w := authz(s, host, "/hooks/github"); w.Code != 200 || w.Header().Get("X-Fam-User") != "" {
		t.Fatalf("public path: %d", w.Code)
	}

	// famd hands the browser a ticket for this host only.
	ticket := func(groups ...string) string {
		tk, _ := s.Keys.Sign("ticket", "alex", []string{host}, time.Minute, &Identity{User: "alex", Groups: groups})
		return tk
	}
	w = authz(s, host, "/.fam/callback?ticket="+url.QueryEscape(ticket("fam-adults"))+"&rd="+url.QueryEscape("/photos?x=1"))
	if w.Code != http.StatusFound || w.Header().Get("Location") != "https://priv-bob.apps.test/photos?x=1" {
		t.Fatalf("callback: %d %s", w.Code, w.Header().Get("Location"))
	}
	sess := w.Result().Cookies()[0]
	if sess.Name != sessionCookie || !sess.HttpOnly || !sess.Secure || sess.Domain != "" {
		t.Fatalf("session cookie must be host-only, HttpOnly, Secure: %+v", sess)
	}
	w = authz(s, host, "/photos", sess)
	if w.Code != 200 || w.Header().Get("X-Fam-User") != "alex" || w.Header().Get("X-Fam-Groups") != "fam-adults" {
		t.Fatalf("signed in: %d %v", w.Code, w.Header())
	}

	// The same session is worthless on another app's host.
	if w := authz(s, "pub-bob.apps.test", "/", sess); w.Header().Get("X-Fam-User") != "" {
		t.Fatal("a session must not carry over to another app")
	}
	// A ticket for another host is refused.
	other, _ := s.Keys.Sign("ticket", "alex", []string{"pub-bob.apps.test"}, time.Minute, &Identity{User: "alex"})
	if w := authz(s, host, "/.fam/callback?ticket="+url.QueryEscape(other)); w.Code != http.StatusBadRequest {
		t.Fatalf("foreign ticket: %d", w.Code)
	}
	// A session token can't be passed off as a ticket.
	if w := authz(s, host, "/.fam/callback?ticket="+url.QueryEscape(sess.Value)); w.Code != http.StatusBadRequest {
		t.Fatalf("session as ticket: %d", w.Code)
	}

	// Wrong group.
	w = authz(s, host, "/.fam/callback?ticket="+url.QueryEscape(ticket("fam-kids")))
	if w := authz(s, host, "/", w.Result().Cookies()[0]); w.Code != http.StatusForbidden {
		t.Fatalf("group: %d", w.Code)
	}
}

func TestRedirectsStayHome(t *testing.T) {
	for in, want := range map[string]string{"/a?b": "/a?b", "//evil.com": "/", "https://evil.com": "/", "/\\evil": "/", "": "/"} {
		if got := localPath(in); got != want {
			t.Errorf("localPath(%q) = %q", in, got)
		}
	}
	s := setup(t)
	for _, rd := range []string{"https://evil.com/", "javascript:alert(1)", "http://priv-bob.apps.test/"} {
		if _, err := s.checkReturn(rd); err == nil {
			t.Errorf("checkReturn(%q) should refuse", rd)
		}
	}
	if _, err := s.checkReturn("https://priv-bob.apps.test/x"); err != nil {
		t.Error(err)
	}
}
