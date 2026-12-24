package portal

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// The CLI's API mirrors the MCP tools.
func (p *Portal) apiRoutes(mux *http.ServeMux, wrap func(http.Handler) http.Handler) {
	h := func(f http.HandlerFunc) http.Handler { return wrap(f) }
	mux.Handle("GET /v1/apps", h(func(w http.ResponseWriter, r *http.Request) {
		t, _, err := p.tenant(r.Context(), r.URL.Query().Get("tenant"))
		if err != nil {
			apiError(w, http.StatusForbidden, err)
			return
		}
		apps, err := p.apps(r.Context(), t)
		if err != nil {
			apiError(w, http.StatusBadGateway, err)
			return
		}
		writeJSON(w, map[string]any{"tenant": t, "apps": apps})
	}))
	mux.Handle("GET /v1/apps/{app}", h(func(w http.ResponseWriter, r *http.Request) {
		t, _, err := p.tenant(r.Context(), r.URL.Query().Get("tenant"))
		if err != nil {
			apiError(w, http.StatusForbidden, err)
			return
		}
		d, err := p.appDetail(r.Context(), t, r.PathValue("app"))
		if err != nil {
			apiError(w, http.StatusNotFound, err)
			return
		}
		writeJSON(w, d)
	}))
	mux.Handle("GET /v1/apps/{app}/logs", h(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		t, _, err := p.tenant(r.Context(), q.Get("tenant"))
		if err != nil {
			apiError(w, http.StatusForbidden, err)
			return
		}
		tail, _ := strconv.ParseInt(q.Get("tail"), 10, 64)
		if tail <= 0 {
			tail = 200
		}
		since, _ := time.ParseDuration(q.Get("since"))
		l, err := p.logs(r.Context(), t, r.PathValue("app"), min(tail, 2000), q.Get("previous") == "true", since)
		if err != nil {
			apiError(w, http.StatusNotFound, err)
			return
		}
		writeJSON(w, map[string]any{"pods": l})
	}))
	mux.Handle("POST /v1/apps/{app}/restart", h(func(w http.ResponseWriter, r *http.Request) {
		t, g, err := p.tenant(r.Context(), r.URL.Query().Get("tenant"))
		if err != nil {
			apiError(w, http.StatusForbidden, err)
			return
		}
		if err := p.restart(r.Context(), t, r.PathValue("app"), g.User); err != nil {
			apiError(w, http.StatusBadGateway, err)
			return
		}
		writeJSON(w, map[string]any{"restarting": r.PathValue("app")})
	}))
}

func apiError(w http.ResponseWriter, code int, err error) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": err.Error()})
}

// me is the CLI's view of who it is signed in as.
func (p *Portal) me(w http.ResponseWriter, r *http.Request) {
	g := grantOf(r.Context())
	writeJSON(w, map[string]any{
		"user": g.User, "email": g.Email, "name": g.Name, "groups": g.Groups,
		"tenants": p.tenantsOf(g.User), "forgejo": p.ForgejoURL, "appsDomain": p.Domain,
	})
}

const forgejoTokenTTL = time.Hour

// forgejoToken hands the CLI a short-lived Forgejo credential for the signed-in
// person: a JWT famd signs, which Forgejo accepts through that person's
// Authorized Integration (whiskey's forgejo provision declares one per family
// member, owned by them, trusting famd as issuer and checking sub == them).
// Nothing long-lived is stored on the family member's computer.
func (p *Portal) forgejoToken(w http.ResponseWriter, r *http.Request) {
	g := grantOf(r.Context())
	if len(p.tenantsOf(g.User)) == 0 {
		http.Error(w, g.User+" isn't a member of any family cluster tenant", http.StatusForbidden)
		return
	}
	tok, err := p.OAuth.SSO.Keys.Sign("forgejo", g.User, []string{ForgejoAudience(p.ForgejoAudience, g.User)}, forgejoTokenTTL,
		map[string]any{"preferred_username": g.User})
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	writeJSON(w, map[string]any{"username": g.User, "token": tok, "expires_in": int(forgejoTokenTTL.Seconds())})
}

// ForgejoAudience is the audience of user's Forgejo JWTs. Forgejo tells
// integrations apart by issuer and audience, so each member's has its own:
// a token minted for alex can't be used through anyone else's.
func ForgejoAudience(base, user string) string { return strings.TrimRight(base, "/") + "/fam/" + user }

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(v)
}
