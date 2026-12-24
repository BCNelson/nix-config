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

	"fam/internal/gateway"
)

func setup(t *testing.T) (*httptest.Server, string) {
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
	(&Portal{OAuth: oauth, Kube: kfake.NewClientset(), Dynamic: dyn, Members: map[string][]string{"bob": {"alex"}},
		Domain: "apps.test", ForgejoURL: "https://git.test", ForgejoAudience: "https://git.test"}).Routes(mux)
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
