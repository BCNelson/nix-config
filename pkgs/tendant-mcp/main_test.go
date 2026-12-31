package main

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// fake is a stand-in tendant. answer gets each GraphQL request.
func fake(t *testing.T, answer func(doc string, vars map[string]any) string) *client {
	t.Helper()
	var challenge string
	mux := http.NewServeMux()
	mux.HandleFunc("GET /auth/oidc/start", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		challenge = q.Get("code_challenge")
		http.Redirect(w, r, q.Get("redirect_uri")+"?"+url.Values{"code": {"c0de"}, "state": {q.Get("state")}}.Encode(), http.StatusSeeOther)
	})
	mux.HandleFunc("POST /auth/native/exchange", func(w http.ResponseWriter, r *http.Request) {
		var in map[string]string
		json.NewDecoder(r.Body).Decode(&in)
		sum := sha256.Sum256([]byte(in["code_verifier"]))
		if in["code"] != "c0de" || base64.RawURLEncoding.EncodeToString(sum[:]) != challenge {
			http.Error(w, "bad", http.StatusBadRequest)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"token": "tok", "expiresAt": time.Now().Add(time.Hour), "user": map[string]any{"displayName": "Ann"}})
	})
	mux.HandleFunc("POST /graphql", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		var in struct {
			DocumentID string
			Variables  map[string]any
		}
		json.NewDecoder(r.Body).Decode(&in)
		w.Write([]byte(answer(in.DocumentID, in.Variables)))
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return &client{url: srv.URL, docPropose: "P", docProposal: "G", sessionFile: filepath.Join(t.TempDir(), "s", "session.json"), http: http.DefaultClient}
}

func signIn(t *testing.T, c *client, token string) {
	t.Helper()
	if err := c.saveSession(&session{URL: c.url, Token: token, ExpiresAt: time.Now().Add(time.Hour)}); err != nil {
		t.Fatal(err)
	}
}

// call goes through a real MCP client session.
func call(t *testing.T, c *client, tool string, args map[string]any) (string, bool) {
	t.Helper()
	ctx := context.Background()
	st, ct := mcp.NewInMemoryTransports()
	if _, err := newServer(c).Connect(ctx, st, nil); err != nil {
		t.Fatal(err)
	}
	cs, err := mcp.NewClient(&mcp.Implementation{Name: "test"}, nil).Connect(ctx, ct, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer cs.Close()
	r, err := cs.CallTool(ctx, &mcp.CallToolParams{Name: tool, Arguments: args})
	if err != nil {
		t.Fatal(err)
	}
	return r.Content[0].(*mcp.TextContent).Text, r.IsError
}

func TestLogin(t *testing.T) {
	c := fake(t, nil)
	s, err := c.login(context.Background(), func(u string) {
		go func() {
			if r, err := http.Get(u); err == nil {
				r.Body.Close()
			}
		}()
	})
	if err != nil || s.Token != "tok" || s.Name != "Ann" {
		t.Fatalf("%+v %v", s, err)
	}
	fi, err := os.Stat(c.sessionFile)
	if err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("session file: %v %v", fi, err)
	}
	if l, err := c.loadSession(); err != nil || l.Token != "tok" {
		t.Fatalf("%+v %v", l, err)
	}
	c.url = "https://elsewhere.example"
	if _, err := c.loadSession(); err != errSignedOut {
		t.Fatalf("a token must stay with its server: %v", err)
	}
}

func TestPropose(t *testing.T) {
	var vars []map[string]any
	c := fake(t, func(doc string, v map[string]any) string {
		if doc != "P" {
			t.Errorf("document %q", doc)
		}
		vars = append(vars, v)
		return `{"data":{"propose":{"id":"p1","state":"pending"}}}`
	})
	signIn(t, c, "tok")
	out, bad := call(t, c, "propose", map[string]any{"title": " Fix\nthe gate ", "details": "It sticks.", "key": "k"})
	if bad || !strings.Contains(out, c.url+"/proposals/p1") {
		t.Fatal(out)
	}
	if vars[0]["text"] != "Fix the gate\n\nIt sticks." || vars[0]["idempotencyKey"] != "tendant-mcp:k" {
		t.Fatalf("%v", vars[0])
	}
	call(t, c, "propose", map[string]any{"title": "a"})
	call(t, c, "propose", map[string]any{"title": "a"})
	if vars[1]["idempotencyKey"] == vars[2]["idempotencyKey"] {
		t.Fatal("without a key every call is a new proposal")
	}
	if _, bad := call(t, c, "propose", map[string]any{"title": "  "}); !bad || len(vars) != 3 {
		t.Fatal("an empty title must be refused")
	}
}

func TestGetProposalTellsNoText(t *testing.T) {
	kind := "request"
	c := fake(t, func(string, map[string]any) string {
		return `{"data":{"proposal":{"id":"p1","state":"decided","sourceKind":"` + kind + `","content":"SECRET","title":"SECRET","outcome":"MERGED","outcomeReason":"SECRET","outcomeTask":{"id":"t1","state":"OPEN","title":"SECRET"}}}}`
	})
	signIn(t, c, "tok")
	out, bad := call(t, c, "get_proposal", map[string]any{"id": "p1"})
	if bad || strings.Contains(out, "SECRET") || !strings.Contains(out, "/tasks/t1") {
		t.Fatal(out)
	}
	kind = "message"
	if out, bad := call(t, c, "get_proposal", map[string]any{"id": "p1"}); !bad || strings.Contains(out, "SECRET") {
		t.Fatal(out)
	}
}

func TestSignedOutAndErrors(t *testing.T) {
	c := fake(t, func(string, map[string]any) string { return `{"data":null,"errors":[{"message":"unknown document"}]}` })
	for _, token := range []string{"", "revoked"} {
		if token != "" {
			signIn(t, c, token)
		}
		if out, bad := call(t, c, "propose", map[string]any{"title": "a"}); !bad || !strings.Contains(out, "tendant-mcp login") {
			t.Fatal(out)
		}
	}
	signIn(t, c, "tok")
	if out, bad := call(t, c, "propose", map[string]any{"title": "a"}); !bad || !strings.Contains(out, "unknown document") {
		t.Fatal(out)
	}
}
