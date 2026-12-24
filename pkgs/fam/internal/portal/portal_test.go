package portal

import (
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynfake "k8s.io/client-go/dynamic/fake"
	kfake "k8s.io/client-go/kubernetes/fake"

	"fam/internal/docs"
	"fam/internal/gateway"
)

func setup(t *testing.T, opts ...func(*Portal)) (*httptest.Server, string) {
	t.Helper()
	keys, err := gateway.LoadKeys(filepath.Join(t.TempDir(), "k.pem"), "")
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	keys.Issuer = srv.URL
	sso := &gateway.SSO{Keys: keys, PublicURL: srv.URL, Apps: &gateway.Apps{Domain: "apps.test"}, Log: slog.New(slog.NewTextHandler(io.Discard, nil))}
	oauth := &gateway.OAuth{SSO: sso}
	app := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "fam.nel.family/v1alpha1", "kind": "FamilyApp",
		"metadata": map[string]any{"name": "blog", "namespace": "t-bob"},
		"spec":     map[string]any{"image": "x"},
	}}
	dyn := dynfake.NewSimpleDynamicClientWithCustomListKinds(runtime.NewScheme(), map[schema.GroupVersionResource]string{familyApps: "FamilyAppList"}, app)
	p := &Portal{OAuth: oauth, Kube: kfake.NewClientset(), Dynamic: dyn, Members: map[string][]string{"bob": {"alex"}, "alice": {"alice"}},
		Domain: "apps.test", ForgejoURL: "https://git.test", ForgejoAudience: "https://git.test",
		Log: slog.New(slog.NewTextHandler(io.Discard, nil))}
	for _, o := range opts {
		o(p)
	}
	p.Routes(mux)
	tok, err := keys.Sign("access", "alex", []string{srv.URL}, time.Hour, &gateway.Grant{Identity: gateway.Identity{User: "alex"}, Client: "c"})
	if err != nil {
		t.Fatal(err)
	}
	return srv, tok
}

func TestMCP(t *testing.T) {
	srv, tok := setup(t)
	call := func(method string, params any) (int, string) {
		b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
		req, _ := http.NewRequest("POST", srv.URL+"/mcp", strings.NewReader(string(b)))
		req.Host = "fam.apps.test" // as through nginx: loopback, public Host
		req.Header.Set("Authorization", "Bearer "+tok)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		req.Header.Set("MCP-Protocol-Version", "2025-06-18")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		out, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(out)
	}
	code, out := call("tools/list", map[string]any{})
	if code != 200 || !strings.Contains(out, "list_apps") {
		t.Fatalf("tools/list: %d %s", code, out)
	}
	code, out = call("tools/call", map[string]any{"name": "list_apps", "arguments": map[string]any{}})
	if code != 200 || !strings.Contains(out, `\"name\":\"blog\"`) && !strings.Contains(out, `"name":"blog"`) {
		t.Fatalf("list_apps: %d %s", code, out)
	}
	code, out = call("tools/call", map[string]any{"name": "list_apps", "arguments": map[string]any{"tenant": "alice"}})
	if code != 200 || !strings.Contains(out, "aren't a member") {
		t.Fatalf("other tenant: %d %s", code, out)
	}
}

// rpc calls the MCP server and returns the JSON-RPC result (the reply may
// come as a JSON body or one SSE event).
func rpc(t *testing.T, srv *httptest.Server, tok, method string, params any) map[string]any {
	t.Helper()
	b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
	req, _ := http.NewRequest("POST", srv.URL+"/mcp", strings.NewReader(string(b)))
	req.Host = "fam.apps.test"
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	req.Header.Set("MCP-Protocol-Version", "2025-06-18")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := io.ReadAll(resp.Body)
	body := string(raw)
	if i := strings.Index(body, "data: "); i >= 0 {
		body = strings.TrimSpace(strings.SplitN(body[i+6:], "\n", 2)[0])
	}
	var out struct {
		Result map[string]any `json:"result"`
		Error  any            `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &out); err != nil || out.Error != nil {
		t.Fatalf("%s: %d %s", method, resp.StatusCode, raw)
	}
	return out.Result
}

func text(r map[string]any) string {
	var b strings.Builder
	for _, key := range []string{"content", "contents", "messages"} {
		items, _ := r[key].([]any)
		for _, it := range items {
			m, _ := it.(map[string]any)
			if c, ok := m["content"].(map[string]any); ok {
				m = c
			}
			s, _ := m["text"].(string)
			b.WriteString(s)
		}
	}
	if sc, ok := r["structuredContent"]; ok {
		j, _ := json.Marshal(sc)
		b.Write(j)
	}
	return b.String()
}

func TestMCPDocs(t *testing.T) {
	srv, tok := setup(t)

	// The MCP tools page lists exactly the tools the server has.
	tools := map[string]bool{}
	for _, it := range rpc(t, srv, tok, "tools/list", map[string]any{})["tools"].([]any) {
		tools[it.(map[string]any)["name"].(string)] = true
	}
	page := docs.Get("mcp-tools").Body
	for name := range tools {
		if !strings.Contains(page, "| `"+name+"` |") {
			t.Errorf("mcp-tools.md doesn't list tool %s", name)
		}
	}
	for _, line := range strings.Split(page, "\n") {
		if name, ok := strings.CutPrefix(line, "| `"); ok && strings.Contains(page[:strings.Index(page, "## Prompts")], line) {
			name, _, _ = strings.Cut(name, "`")
			if !tools[name] {
				t.Errorf("mcp-tools.md lists %s, which isn't a tool", name)
			}
		}
	}

	call := func(name string, args map[string]any) string {
		return text(rpc(t, srv, tok, "tools/call", map[string]any{"name": name, "arguments": args}))
	}
	guide := call("platform_guide", map[string]any{})
	if !strings.Contains(guide, "https://git.test") || !strings.Contains(guide, srv.URL+"/docs") || strings.Contains(guide, "{{") ||
		!strings.Contains(guide, "troubleshooting") {
		t.Errorf("platform_guide: addresses filled in and pages listed:\n%s", guide)
	}
	if s := call("read_doc", map[string]any{"page": "sign-in", "section": "group changes"}); !strings.HasPrefix(s, "## Group changes") || strings.Contains(s, "## Testing locally") {
		t.Errorf("read_doc section: %q", s)
	}
	if s := call("read_doc", map[string]any{"page": "data#backups"}); !strings.HasPrefix(s, "## Backups") {
		t.Errorf("read_doc page#section: %q", s)
	}
	if s := call("read_doc", map[string]any{"page": "start"}); !strings.Contains(s, "apps.test") || strings.Contains(s, "{{domain}}") {
		t.Errorf("read_doc expands placeholders: %q", s[:200])
	}
	if s := call("read_doc", map[string]any{"page": "nope"}); !strings.Contains(s, "no page") || !strings.Contains(s, "sign-in") {
		t.Errorf("read_doc unknown page lists the pages: %q", s)
	}
	if s := call("search_docs", map[string]any{"query": "postgres"}); !strings.Contains(s, `"slug":"data"`) {
		t.Errorf("search_docs postgres: %s", s)
	}
	if s := call("list_docs", map[string]any{}); !strings.Contains(s, `"page":"guestbook"`) {
		t.Errorf("list_docs: %s", s)
	}

	res := rpc(t, srv, tok, "resources/list", map[string]any{})
	if j, _ := json.Marshal(res); !strings.Contains(string(j), "fam://docs/start") || !strings.Contains(string(j), "fam://docs/guide") {
		t.Errorf("resources/list: %s", j)
	}
	if s := text(rpc(t, srv, tok, "resources/read", map[string]any{"uri": "fam://docs/sign-in"})); !strings.HasPrefix(s, "# Sign-in") {
		t.Errorf("resources/read: %q", s)
	}

	prompts := rpc(t, srv, tok, "prompts/list", map[string]any{})
	if j, _ := json.Marshal(prompts); !strings.Contains(string(j), "new_app") || !strings.Contains(string(j), "fix_app") {
		t.Errorf("prompts/list: %s", j)
	}
	if s := text(rpc(t, srv, tok, "prompts/get", map[string]any{"name": "fix_app", "arguments": map[string]any{"app": "blog"}})); !strings.Contains(s, `"blog"`) || !strings.Contains(s, "fam clone blog") {
		t.Errorf("prompts/get fix_app: %q", s)
	}
}

func TestDocsHTTP(t *testing.T) {
	srv, tok := setup(t)
	noRedirect := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	get := func(path string, hdr ...string) (int, string, http.Header) {
		req, _ := http.NewRequest("GET", srv.URL+path, nil)
		for i := 0; i+1 < len(hdr); i += 2 {
			req.Header.Set(hdr[i], hdr[i+1])
		}
		resp, err := noRedirect.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(b), resp.Header
	}
	bearer := "Bearer " + tok

	// Family members only: a browser is sent to sign in, a script told to.
	if code, _, h := get("/docs/start", "Accept", "text/html"); code != http.StatusFound || !strings.Contains(h.Get("Location"), "/auth/login") {
		t.Errorf("anonymous browser: %d %s", code, h.Get("Location"))
	}
	if code, _, _ := get("/docs/start.md"); code != http.StatusUnauthorized {
		t.Errorf("anonymous script: %d", code)
	}
	if code, _, _ := get("/docs/start", "Authorization", "Bearer nonsense"); code != http.StatusUnauthorized {
		t.Errorf("bad token: %d", code)
	}

	code, body, _ := get("/docs", "Authorization", bearer)
	if code != 200 || !strings.Contains(body, `href="/docs/guestbook"`) {
		t.Errorf("index: %d", code)
	}
	code, body, _ = get("/docs/sign-in", "Authorization", bearer)
	if code != 200 || !strings.Contains(body, `id="group-changes"`) || !strings.Contains(body, `aria-current="page"`) || !strings.Contains(body, "<table>") {
		t.Errorf("page: %d", code)
	}
	if code, body, _ = get("/docs/start.md", "Authorization", bearer); code != 200 || !strings.HasPrefix(body, "# Start here") || !strings.Contains(body, srv.URL+"/install.sh") {
		t.Errorf("markdown: %d %.80s", code, body)
	}
	if code, body, _ = get("/docs/sign-in.md?section=group+changes", "Authorization", bearer); code != 200 || !strings.HasPrefix(body, "## Group changes") {
		t.Errorf("markdown section: %d %.80s", code, body)
	}
	if code, body, _ = get("/docs.md", "Authorization", bearer); code != 200 || !strings.Contains(body, "Tutorials:") {
		t.Errorf("index text: %d %s", code, body)
	}
	if code, body, _ = get("/docs/search.json?q=oom", "Authorization", bearer); code != 200 || !strings.Contains(body, `"slug":"troubleshooting"`) {
		t.Errorf("search.json: %d %s", code, body)
	}
	if code, body, _ = get("/docs/search?q=volume+backup", "Authorization", bearer); code != 200 || !strings.Contains(body, `href="/docs/data#backups"`) {
		t.Errorf("search page: %d", code)
	}
	if code, _, _ = get("/docs/nope", "Authorization", bearer); code != 404 {
		t.Errorf("unknown page: %d", code)
	}
}
