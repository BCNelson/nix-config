package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	pluginv1 "github.com/Silo-Server/silo-plugin-sdk/pkg/pluginproto/silo/plugin/v1"
	"google.golang.org/protobuf/types/known/structpb"
)

const issuer = "https://auth.example.test/application/o/silo/"

// fakes is a HolyArrs (patched: people are made by OIDC subject) and a Silo
// where account 7 is ana (main profile capped at PG-13), 8 signs in only
// with a password, 9 is bo (a cap HolyArrs refuses) and 10 is the owner.
type fakes struct {
	holyarrs, silo *httptest.Server
	mu             sync.Mutex
	asks           []string // "<subject or owner> <body>"
	edits          []string // "<path> <body>"
	people         map[string]bool
}

func newFakes(t *testing.T) *fakes {
	f := &fakes{people: map[string]bool{"uuid-owner": true}}
	body := func(r *http.Request) string {
		var b map[string]any
		_ = json.NewDecoder(r.Body).Decode(&b)
		raw, _ := json.Marshal(b)
		return string(raw)
	}
	f.holyarrs = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Api-Key") != "hk" {
			http.Error(w, `{"error":"API key not accepted"}`, 401)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		if sub, ok := strings.CutPrefix(r.URL.Path, "/api/v1/users/oidc:"); ok && r.Method == "PUT" {
			b := body(r)
			f.edits = append(f.edits, r.URL.Path+" "+b)
			if strings.Contains(b, `"max_rating":"XX"`) {
				http.Error(w, `{"error":"unknown age rating"}`, 400)
				return
			}
			f.people[sub] = true
			if sub == "uuid-owner" {
				_, _ = w.Write([]byte(`{"id":1,"role":"owner","created":false}`))
				return
			}
			_, _ = w.Write([]byte(`{"id":5,"role":"member","created":true}`))
			return
		}
		switch r.Method + " " + r.URL.Path {
		case "PUT /api/v1/ask-limits/5":
			f.edits = append(f.edits, r.URL.Path+" "+body(r))
		case "POST /api/v1/asks":
			b := body(r)
			who := r.Header.Get(forOIDCSubject)
			if who != "" && !f.people[who] {
				w.WriteHeader(403)
				_, _ = w.Write([]byte(`{"error":"` + notLinked + `"}`))
				return
			}
			if who == "" {
				who = "owner"
			}
			f.asks = append(f.asks, who+" "+b)
			w.WriteHeader(201)
			_, _ = w.Write([]byte(`{"ask":{"id":41,"state":"approved","state_label":"Approved","step":{"kind":"searching"}}}`))
		case "GET /api/v1/asks/41":
			_, _ = w.Write([]byte(`{"id":41,"state":"approved","state_label":"Approved","step":{"kind":"downloading"},
				"download":{"phase":"downloading","downloads":1,"size":1000,"size_left":250,"eta":60}}`))
		case "GET /api/v1/asks/42":
			_, _ = w.Write([]byte(`{"id":42,"state":"turned_down","state_label":"Turned down","note":"already on Netflix"}`))
		case "GET /api/v1/asks/43":
			http.Error(w, `{"error":"no such ask"}`, 404)
		case "GET /api/v1/asks/44":
			http.Error(w, `{"error":"busy"}`, 503)
		case "GET /api/v1/settings/asks":
			_, _ = w.Write([]byte(`{"qualities":{"movie":[{"id":"standard","name":""},{"id":"4k","name":"4K","extra":true}],"show":[{"id":"standard"},{"id":"anime","name":"Anime"}]}}`))
		case "GET /api/v1/health":
			_, _ = w.Write([]byte(`{"ok":true,"version":"1.4.12"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	ident := func(sub string) string {
		return `{"items":[{"external_subject":"` + strings.TrimSuffix(issuer, "/") + `|` + sub + `"}]}`
	}
	silo := map[string]string{
		"/api/v2/admin/users/7/identities":     `{"items":[{"external_subject":"https://elsewhere.test/|nope"},{"external_subject":"` + issuer + `|uuid-ana"}]}`,
		"/api/v2/admin/users/7":                `{"id":"7","username":"ana"}`,
		"/api/v2/admin/users/7/profiles":       `{"items":[{"id":"p-kid","is_primary":false},{"id":"p-ana","is_primary":true}]}`,
		"/api/v2/admin/users/7/profiles/p-ana": `{"id":"p-ana","max_content_rating":"PG-13"}`,
		"/api/v2/admin/users/8/identities":     `{"items":[]}`,
		"/api/v2/admin/users/9/identities":     ident("uuid-bo"),
		"/api/v2/admin/users/9":                `{"id":"9","username":"bo"}`,
		"/api/v2/admin/users/9/profiles":       `{"items":[{"id":"p-bo","is_primary":true}]}`,
		"/api/v2/admin/users/9/profiles/p-bo":  `{"id":"p-bo","max_content_rating":"XX"}`,
		"/api/v2/admin/users/10/identities":    ident("uuid-owner"),
		"/api/v2/admin/users/10":               `{"id":"10","username":"bcnelson"}`,
		"/api/v2/admin/users/10/profiles":      `{"items":[]}`,
	}
	f.silo = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer sk" {
			w.WriteHeader(401)
			return
		}
		if v, ok := silo[r.URL.Path]; ok {
			_, _ = w.Write([]byte(v))
			return
		}
		w.WriteHeader(404)
	}))
	t.Cleanup(f.holyarrs.Close)
	t.Cleanup(f.silo.Close)
	return f
}

func (f *fakes) router() *router {
	r := &router{now: func() time.Time { return time.Unix(1_000_000, 0) }}
	r.silo.Store(newSilo(f.silo.URL, "sk", issuer))
	return r
}

func (f *fakes) conn(t *testing.T, cfg map[string]any) *pluginv1.RouterConnection {
	s, err := structpb.NewStruct(cfg)
	if err != nil {
		t.Fatal(err)
	}
	return &pluginv1.RouterConnection{Id: "c1", BaseUrl: f.holyarrs.URL, ApiKey: "hk", Config: s}
}

func (f *fakes) taken() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := f.asks
	f.asks = nil
	return out
}

func (f *fakes) edited() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := f.edits
	f.edits = nil
	return out
}

func fulfill(t *testing.T, r *router, c *pluginv1.RouterConnection, user int64, d *pluginv1.RequestDescriptor, q ...*pluginv1.RequestedQuality) *pluginv1.FulfillResponse {
	t.Helper()
	d.RequesterUserId = user
	resp, err := r.Fulfill(context.Background(), &pluginv1.FulfillRequest{Request: d, Qualities: q, Connections: []*pluginv1.RouterConnection{c}})
	if err != nil {
		t.Fatal(err)
	}
	return resp
}

var (
	hd    = &pluginv1.RequestedQuality{Id: "1080p"}
	uhd   = &pluginv1.RequestedQuality{Id: "2160p", Is4K: true}
	movie = func() *pluginv1.RequestDescriptor {
		return &pluginv1.RequestDescriptor{MediaType: "movie", ExternalIds: map[string]string{"tmdb": "604"}}
	}
	series = func() *pluginv1.RequestDescriptor {
		return &pluginv1.RequestDescriptor{MediaType: "series", ExternalIds: map[string]string{"tvdb": "121361", "tmdb": "1399"}, Seasons: []int32{1, 2}}
	}
)

func TestFulfillMakesThePersonAndAsksAsThem(t *testing.T) {
	f := newFakes(t)
	r := f.router()
	c := f.conn(t, map[string]any{"supports_4k": true, "quality": "anime"})

	resp := fulfill(t, r, c, 7, series(), hd, uhd)
	if len(resp.Targets) != 2 || resp.Targets[0].ExternalId != "41" || resp.Targets[0].Status != "queued" ||
		resp.Targets[0].ExternalStatus != "Approved" || resp.Targets[1].Quality != "2160p" {
		t.Fatalf("targets: %v", resp)
	}
	want := []string{
		`/api/v1/users/oidc:uuid-ana {"max_rating":"PG-13","name":"ana","perms":["ask","auto_approve","auto_approve_shows","ask_four_k","auto_approve_four_k"],"rating_country":"US","role":"member"}`,
		`/api/v1/ask-limits/5 {"movies_per_week":0,"music_per_week":0,"shows_per_week":0}`,
	}
	if got := f.edited(); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("edits:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	wantAsks := []string{
		`uuid-ana {"id":"tmdb:1399","kind":"show","quality":"anime","seasons":[1,2]}`,
		`uuid-ana {"four_k":true,"id":"tmdb:1399","kind":"show","seasons":[1,2]}`,
	}
	if got := f.taken(); strings.Join(got, "\n") != strings.Join(wantAsks, "\n") {
		t.Fatalf("asks:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(wantAsks, "\n"))
	}

	// Soon after, with the same profile: no edit, just the ask.
	fulfill(t, r, c, 7, movie(), hd)
	if got := f.edited(); len(got) != 0 {
		t.Fatalf("edited again: %v", got)
	}
	// 4K off: only HD goes out, and the account loses the 4K rights.
	resp = fulfill(t, r, f.conn(t, map[string]any{}), 7, movie(), hd, uhd)
	if len(resp.Targets) != 1 || !strings.Contains(strings.Join(f.edited(), " "), `"perms":["ask","auto_approve","auto_approve_shows"]`) {
		t.Fatalf("no 4K: %v", resp.Targets)
	}
}

func TestFulfillOddPeople(t *testing.T) {
	f := newFakes(t)
	r := f.router()
	c := f.conn(t, map[string]any{})

	// A cap HolyArrs refuses is left off; the ask still goes out as them.
	fulfill(t, r, c, 9, movie(), hd)
	edits := f.edited()
	if len(edits) != 3 || !strings.Contains(edits[0], `"max_rating":"XX"`) || strings.Contains(edits[1], "max_rating") {
		t.Fatalf("bo: %v", edits)
	}
	if got := f.taken(); len(got) != 1 || !strings.HasPrefix(got[0], "uuid-bo ") {
		t.Fatalf("bo asks: %v", got)
	}
	// The owner is left as is: no limit change, asked as them.
	fulfill(t, r, c, 10, movie(), hd)
	if edits := f.edited(); len(edits) != 1 || f.taken()[0] != `uuid-owner {"id":"tmdb:604","kind":"movie"}` {
		t.Fatalf("owner: %v", edits)
	}
	// No sign-in identity: fails by default, or asks as the owner.
	resp := fulfill(t, r, c, 8, movie(), hd)
	if len(resp.Targets) != 1 || resp.Targets[0].Status != "failed" || !strings.Contains(resp.Targets[0].Message, "shared sign-in") {
		t.Fatalf("8, fail: %v", resp.Targets)
	}
	if got := f.taken(); len(got) != 0 {
		t.Fatalf("8 asked anyway: %v", got)
	}
	resp = fulfill(t, r, f.conn(t, map[string]any{"unlinked": "owner"}), 8, movie(), hd)
	if resp.Targets[0].Status != "queued" || f.taken()[0] != `owner {"id":"tmdb:604","kind":"movie"}` || len(f.edited()) != 0 {
		t.Fatalf("8, owner: %v", resp.Targets)
	}
	// No Silo settings: nothing is asked, and the reason says what to set.
	r.silo.Store(newSilo(f.silo.URL, "", ""))
	if resp := fulfill(t, r, f.conn(t, map[string]any{"unlinked": "owner"}), 7, movie(), hd); len(resp.Targets) != 0 || !strings.Contains(resp.Message, "settings") {
		t.Fatalf("unconfigured: %v", resp)
	}
	// A movie without a TMDB id can't be asked for.
	if resp := fulfill(t, f.router(), c, 7, &pluginv1.RequestDescriptor{MediaType: "movie", ExternalIds: map[string]string{"imdb": "tt1"}}, hd); !strings.Contains(resp.Message, "TMDB") {
		t.Fatalf("no tmdb: %v", resp)
	}
}

func TestCheckStatus(t *testing.T) {
	f := newFakes(t)
	r := f.router()
	c := f.conn(t, map[string]any{})
	ref := func(id string) *pluginv1.TargetRef {
		return &pluginv1.TargetRef{Quality: "1080p", ConnectionId: "c1", ExternalId: id}
	}
	resp, err := r.CheckStatus(context.Background(), &pluginv1.CheckStatusRequest{
		Targets:     []*pluginv1.TargetRef{ref("41"), ref("42"), ref("43"), ref("44"), ref("x"), {ConnectionId: "gone", ExternalId: "41"}},
		Connections: []*pluginv1.RouterConnection{c},
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(resp.Statuses) != 3 {
		t.Fatalf("statuses: %v", resp.Statuses)
	}
	dl, down, gone := resp.Statuses[0], resp.Statuses[1], resp.Statuses[2]
	p := dl.GetProgress()
	if dl.Status != "downloading" || p.GetPhase() != "downloading" || p.GetBytesTotal() != 1000 || p.GetBytesLeft() != 250 ||
		p.GetEstimatedCompletion().AsTime().Unix() != 1_000_060 || dl.Quality != "1080p" || dl.ConnectionId != "c1" {
		t.Fatalf("downloading: %v", dl)
	}
	if down.Status != "failed" || down.Message != "Turned down in HolyArrs: already on Netflix" {
		t.Fatalf("turned down: %v", down)
	}
	if gone.Status != "failed" || !strings.Contains(gone.Message, "removed") {
		t.Fatalf("removed: %v", gone)
	}
}

func TestOptionsAndTest(t *testing.T) {
	f := newFakes(t)
	r := f.router()
	c := f.conn(t, map[string]any{})
	opts, err := r.ListConfigOptions(context.Background(), &pluginv1.ListConfigOptionsRequest{Connection: c})
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, o := range opts.OptionsByField["quality"].GetOptions() {
		got = append(got, o.Value+"="+o.Label)
	}
	if strings.Join(got, ",") != "=Person's default,standard=standard,anime=Anime" {
		t.Fatalf("options: %v", got)
	}
	tr, _ := r.TestConnection(context.Background(), &pluginv1.TestConnectionRequest{Connection: c})
	if !tr.Ok || tr.Message != "HolyArrs 1.4.12" {
		t.Fatalf("test: %v", tr)
	}
	c.ApiKey = "wrong"
	if tr, _ := r.TestConnection(context.Background(), &pluginv1.TestConnectionRequest{Connection: c}); tr.Ok {
		t.Fatalf("wrong key passed: %v", tr)
	}
}
