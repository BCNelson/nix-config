package gateway

import (
	"encoding/json"
	"net/http"
	"net/url"
	"slices"
	"strings"

	"fam/internal/controller"
)

// Identity headers the app receives. Traefik deletes any a client sends
// (the fam-strip middleware) before asking the gateway, then copies these
// from the gateway's answer, so an app can trust them.
var IdentityHeaders = []string{"X-Fam-User", "X-Fam-Email", "X-Fam-Name", "X-Fam-Groups"}

// Authz answers Traefik's forwardAuth for every request to a tenant app:
// 2xx lets it through (with the identity headers), anything else goes back
// to the browser as is.
// GatewayHeader is set on every answer the gateway itself gives.
const GatewayHeader = "X-Fam-Gateway"

func (s *SSO) Authz(w http.ResponseWriter, r *http.Request) {
	// Marks the gateway's own answers (Traefik passes a refusal through
	// whole). The controller's route check counts a marked answer as "the
	// route is loaded": a required app answers it 401, never 2xx. Passes
	// drop it (Traefik copies only authResponseHeaders on a 2xx).
	w.Header().Set(GatewayHeader, "1")
	host := r.Header.Get("X-Forwarded-Host")
	proto := r.Header.Get("X-Forwarded-Proto")
	if proto == "" {
		proto = "http"
	}
	uri := r.Header.Get("X-Forwarded-Uri")
	if !strings.HasPrefix(uri, "/") {
		uri = "/" + uri
	}
	path, rawQuery, _ := strings.Cut(uri, "?")
	q, _ := url.ParseQuery(rawQuery)
	w.Header().Set("Cache-Control", "no-store")

	app := s.Apps.Lookup(host)
	if app == nil {
		// Not ours (Traefik answers 404 for it anyway).
		s.pass(w, nil)
		return
	}

	switch path {
	case "/.fam/callback":
		var id Identity
		if _, err := s.Keys.Verify(q.Get("ticket"), "ticket", host, &id); err != nil {
			page(w, http.StatusBadRequest, "Sign-in expired", "Go back and sign in again.")
			return
		}
		sess, err := s.Keys.Sign("session", id.User, []string{host}, sessionTTL, &id)
		if err != nil {
			page(w, http.StatusInternalServerError, "Can't sign in", err.Error())
			return
		}
		http.SetCookie(w, s.cookie(sessionCookie, sess, "/", sessionTTL))
		http.Redirect(w, r, proto+"://"+host+localPath(q.Get("rd")), http.StatusFound)
		return
	case "/.fam/login":
		http.Redirect(w, r, s.LoginURL(proto+"://"+host+localPath(q.Get("rd"))), http.StatusFound)
		return
	case "/.fam/logout":
		// The app's session, then famd's: otherwise the next page of a
		// required app would sign them straight back in.
		http.SetCookie(w, s.cookie(sessionCookie, "", "/", -1))
		http.Redirect(w, r, s.PublicURL+"/auth/logout", http.StatusFound)
		return
	}

	id := s.session(r, host)
	auth := app.Spec.Auth
	if auth.Mode != controller.AuthRequired || publicPath(path, auth.PublicPaths) {
		s.pass(w, id)
		return
	}
	if id == nil {
		if wantsPage(r) {
			http.Redirect(w, r, s.LoginURL(proto+"://"+host+uri), http.StatusFound)
		} else {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "sign-in required", "login": "/.fam/login"})
		}
		return
	}
	if len(auth.Groups) > 0 && !slices.ContainsFunc(id.Groups, func(g string) bool { return slices.Contains(auth.Groups, g) }) {
		page(w, http.StatusForbidden, "Not for you, sorry",
			"This app is only open to members of "+strings.Join(auth.Groups, ", ")+".")
		return
	}
	s.pass(w, id)
}

func (s *SSO) session(r *http.Request, host string) *Identity {
	for _, c := range r.Cookies() {
		if c.Name != sessionCookie {
			continue
		}
		var id Identity
		if _, err := s.Keys.Verify(c.Value, "session", host, &id); err == nil && id.User != "" {
			return &id
		}
	}
	return nil
}

// pass lets the request through. Every identity header is always set --
// empty for an anonymous visitor -- so nothing a client sent can survive.
func (s *SSO) pass(w http.ResponseWriter, id *Identity) {
	vals := []string{"", "", "", ""}
	if id != nil {
		vals = []string{id.User, id.Email, id.Name, joinGroups(id.Groups)}
	}
	for i, h := range IdentityHeaders {
		w.Header().Set(h, vals[i])
	}
	w.WriteHeader(http.StatusOK)
}

func publicPath(path string, prefixes []string) bool {
	for _, p := range prefixes {
		if path == p || strings.HasPrefix(path, strings.TrimSuffix(p, "/")+"/") {
			return true
		}
	}
	return false
}

// localPath keeps redirects on the app's own host.
func localPath(rd string) string {
	if !strings.HasPrefix(rd, "/") || strings.HasPrefix(rd, "//") || strings.HasPrefix(rd, "/\\") {
		return "/"
	}
	return rd
}

func wantsPage(r *http.Request) bool {
	m := r.Header.Get("X-Forwarded-Method")
	return (m == "" || m == http.MethodGet || m == http.MethodHead) && strings.Contains(r.Header.Get("Accept"), "text/html")
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}
