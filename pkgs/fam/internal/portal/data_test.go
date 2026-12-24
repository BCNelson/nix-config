package portal

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	kfake "k8s.io/client-go/kubernetes/fake"

	"fam/internal/controller"
	"fam/internal/data"
)

func TestDataTools(t *testing.T) {
	running := func(ns string) *corev1.Pod {
		return &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: "guest-1", Namespace: ns, Labels: map[string]string{controller.AppLabel: "guest"}},
			Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app",
				VolumeMounts: []corev1.VolumeMount{{Name: "data", MountPath: "/data"}}}}},
			Status: corev1.PodStatus{Phase: corev1.PodRunning, EphemeralContainerStatuses: []corev1.ContainerStatus{{
				Name: "fam-data-1", State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{}}}}},
		}
	}
	var namespaces []string
	acc := &data.Access{Kube: kfake.NewClientset(running("t-bob"), running("t-alice")),
		Exec: func(_ context.Context, _, ns, _, _ string, cmd []string, stdin string) (string, string, error) {
			namespaces = append(namespaces, ns)
			if cmd[1] == "sources" {
				return "sqlite\t/data/guest.db\t4096\n", "", nil
			}
			return "id,message\n1,hi from " + ns + "\n", "", nil
		}}
	srv, tok := setup(t, func(p *Portal) { p.Data = acc })

	call := func(name string, args map[string]any) map[string]any {
		return rpc(t, srv, tok, "tools/call", map[string]any{"name": name, "arguments": args})
	}
	if s := text(call("data_sources", map[string]any{"app": "guest"})); !strings.Contains(s, "/data/guest.db") {
		t.Errorf("data_sources: %s", s)
	}
	if s := text(call("query_data", map[string]any{"app": "guest", "sql": "select * from entries"})); !strings.Contains(s, "hi from t-bob") {
		t.Errorf("query_data: %s", s)
	}
	// alex is in bob, not alice: alice's data is not theirs to read.
	r := call("query_data", map[string]any{"app": "guest", "tenant": "alice", "sql": "select 1"})
	if r["isError"] != true || !strings.Contains(text(r), "aren't a member") {
		t.Errorf("other tenant: %v", r)
	}
	for _, ns := range namespaces {
		if ns != "t-bob" {
			t.Errorf("ran in %s", ns)
		}
	}

	// The CLI's API.
	req, _ := http.NewRequest("POST", srv.URL+"/v1/apps/guest/data/query", strings.NewReader(`{"sql":"select 1","limit":5}`))
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var res data.Result
	_ = json.NewDecoder(resp.Body).Decode(&res)
	if resp.StatusCode != 200 || res.Source != "sqlite /data/guest.db" || len(res.Rows) != 1 {
		t.Errorf("API: %d %+v", resp.StatusCode, res)
	}
	req, _ = http.NewRequest("GET", srv.URL+"/v1/apps/guest/data?tenant=alice", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, _ = http.DefaultClient.Do(req)
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != 403 {
		t.Errorf("API other tenant: %d %s", resp.StatusCode, b)
	}
	resp, _ = http.Get(srv.URL + "/v1/apps/guest/data")
	if resp.StatusCode != 401 {
		t.Errorf("API without a token: %d", resp.StatusCode)
	}
}

func TestDataOff(t *testing.T) {
	srv, tok := setup(t)
	r := rpc(t, srv, tok, "tools/call", map[string]any{"name": "query_data", "arguments": map[string]any{"app": "guest", "sql": "select 1"}})
	if r["isError"] != true || !strings.Contains(text(r), "isn't turned on") {
		t.Errorf("%v", r)
	}
}
