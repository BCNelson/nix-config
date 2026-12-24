package data

import (
	"context"
	"errors"
	"reflect"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
	"k8s.io/client-go/util/exec"

	"fam/internal/controller"
)

func TestParseSources(t *testing.T) {
	got := parseSources("sqlite\t/data/app.db\t8192\nsqlite\t/data/old.db\t0\npostgres\t0\tapp,postgres,\n")
	want := []Source{
		{Kind: "sqlite", File: "/data/app.db", SizeBytes: 8192},
		{Kind: "sqlite", File: "/data/old.db"},
		{Kind: "postgres", Databases: []string{"app", "postgres"}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v", got)
	}
	// Something on the port that isn't Postgres: not a source.
	if got := parseSources("postgres\t2\tpsql: error: connection refused,\n"); len(got) != 0 {
		t.Fatalf("got %+v", got)
	}
	got = parseSources("postgres\t2\tpsql: error: FATAL:  password authentication failed for user \"postgres\",\n")
	if len(got) != 1 || !strings.Contains(got[0].Note, "wants a password") {
		t.Fatalf("got %+v", got)
	}
	got = parseSources("postgres\t2\tpsql: error: connection to server at \"127.0.0.1\", port 5432 failed: FATAL:  role \"postgres\" does not exist,\n")
	if len(got) != 1 || got[0].Note != `this Postgres refused the postgres user (say which user and database): role "postgres" does not exist` {
		t.Fatalf("got %+v", got)
	}
	if _, args, err := pick(got, Query{User: "app", Database: "app"}, "5432"); err != nil || args[3] != "app" || args[4] != "app" {
		t.Fatalf("explicit user: %v %v", args, err)
	}
	if got := parseSources(""); len(got) != 0 {
		t.Fatalf("got %+v", got)
	}
}

func TestPick(t *testing.T) {
	one := []Source{{Kind: "sqlite", File: "/data/app.db"}}
	two := []Source{{Kind: "sqlite", File: "/data/a.db"}, {Kind: "sqlite", File: "/data/b.db"}}
	pg := []Source{{Kind: "postgres", Databases: []string{"postgres"}}}
	for _, c := range []struct {
		name string
		srcs []Source
		q    Query
		src  string
		args []string
		err  string
	}{
		{"only file", one, Query{}, "sqlite /data/app.db", []string{"fam-data", "sqlite", "/data/app.db"}, ""},
		{"named file", two, Query{File: "/data/b.db"}, "sqlite /data/b.db", []string{"fam-data", "sqlite", "/data/b.db"}, ""},
		{"which file", two, Query{}, "", nil, "say which (file): /data/a.db, /data/b.db"},
		{"no such file", one, Query{File: "/etc/passwd"}, "", nil, "no SQLite file /etc/passwd"},
		{"postgres", pg, Query{}, "postgres postgres", []string{"fam-data", "postgres", "5432", "postgres", "postgres"}, ""},
		{"postgres db", pg, Query{Database: "app", User: "app"}, "postgres app", []string{"fam-data", "postgres", "5432", "app", "app"}, ""},
		{"nothing", nil, Query{}, "", nil, "no data to query"},
		{"password", []Source{{Kind: "postgres", Note: "this Postgres wants a password"}}, Query{}, "", nil, "wants a password"},
	} {
		src, args, err := pick(c.srcs, c.q, "5432")
		if c.err != "" {
			if err == nil || !strings.Contains(err.Error(), c.err) {
				t.Errorf("%s: err %v, want %q", c.name, err, c.err)
			}
			continue
		}
		if err != nil || src != c.src || !reflect.DeepEqual(args, c.args) {
			t.Errorf("%s: %q %q %v", c.name, src, args, err)
		}
	}
}

func TestParseCSV(t *testing.T) {
	r, err := parseCSV("id,name\n1,\"a, b\"\n2,\"two\nlines\"\n3,NULL\n", 2)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(r.Columns, []string{"id", "name"}) || len(r.Rows) != 2 || r.Rows[0][1] != "a, b" || r.Rows[1][1] != "two\nlines" {
		t.Fatalf("got %+v", r)
	}
	if !r.Truncated || !strings.Contains(r.Note, "first 2 rows") {
		t.Fatalf("not truncated: %+v", r)
	}
	r, _ = parseCSV("", 10)
	if r.Note == "" || r.Rows == nil || r.Columns == nil {
		t.Fatalf("empty: %+v", r)
	}
}

func TestCommandsAreText(t *testing.T) {
	for _, q := range []string{".tables", "  .schema guestbook", `\dt`, `\d guestbook`} {
		if !isCommand(q) {
			t.Errorf("%q isn't a command", q)
		}
	}
	if isCommand("select '.'") {
		t.Error("select is a command")
	}
	kube := fake.NewClientset(pod("guest-1", time.Minute, corev1.PodRunning, true))
	a := &Access{Kube: kube, Exec: func(_ context.Context, _, _, _, _ string, cmd []string, _ string) (string, string, error) {
		if cmd[1] == "sources" {
			return "sqlite\t/data/guest.db\t4096\n", "", nil
		}
		return "guestbook  users\n", "", nil
	}}
	res, err := a.Run(context.Background(), "bob", "guest", Query{SQL: ".tables"})
	if err != nil || res.Text != "guestbook  users\n" || len(res.Rows) != 0 {
		t.Fatalf("%+v %v", res, err)
	}
}

func TestHelperError(t *testing.T) {
	err := helperError(exec.CodeExitError{Err: errors.New("x"), Code: 1}, "Parse error near line 1: no such table: gusts\n")
	if err.Error() != "Parse error near line 1: no such table: gusts" {
		t.Fatal(err)
	}
	if err := helperError(exec.CodeExitError{Err: errors.New("x"), Code: 124}, ""); !strings.Contains(err.Error(), "30 seconds") {
		t.Fatal(err)
	}
}

func TestCapped(t *testing.T) {
	c := capped{max: 5}
	if n, err := c.Write([]byte("abc")); n != 3 || err != nil {
		t.Fatal(n, err)
	}
	if n, err := c.Write([]byte("defg")); n != 2 || err != errFull || c.String() != "abcde" || !c.full {
		t.Fatal(n, err, c.String())
	}
}

func pod(name string, age time.Duration, phase corev1.PodPhase, helper bool) *corev1.Pod {
	p := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "t-bob", Labels: map[string]string{controller.AppLabel: "guest"},
			CreationTimestamp: metav1.NewTime(time.Now().Add(-age))},
		Spec: corev1.PodSpec{Containers: []corev1.Container{{
			Name: "app", Ports: []corev1.ContainerPort{{ContainerPort: 8080}},
			VolumeMounts: []corev1.VolumeMount{{Name: "data", MountPath: "/data", ReadOnly: true}},
		}}},
		Status: corev1.PodStatus{Phase: phase},
	}
	if helper {
		p.Status.EphemeralContainerStatuses = []corev1.ContainerStatus{{Name: "fam-data-1",
			State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{}}}}
	}
	return p
}

func TestRunUsesNewestRunningPod(t *testing.T) {
	kube := fake.NewClientset(
		pod("guest-old", time.Hour, corev1.PodRunning, true),
		pod("guest-new", time.Minute, corev1.PodRunning, true),
		pod("guest-next", time.Second, corev1.PodPending, false),
	)
	var calls []string
	a := &Access{Kube: kube, Exec: func(_ context.Context, tenant, ns, pod, container string, cmd []string, stdin string) (string, string, error) {
		calls = append(calls, strings.Join(append([]string{tenant, ns, pod, container}, cmd...), " ")+" <"+stdin)
		if cmd[1] == "sources" {
			return "sqlite\t/data/guest.db\t4096\n", "", nil
		}
		return "id,message\n1,hello\n", "", nil
	}}
	res, err := a.Run(context.Background(), "bob", "guest", Query{SQL: "select * from guestbook"})
	if err != nil {
		t.Fatal(err)
	}
	if res.Source != "sqlite /data/guest.db" || len(res.Rows) != 1 || res.Rows[0][1] != "hello" {
		t.Fatalf("got %+v", res)
	}
	want := []string{
		"bob t-bob guest-new fam-data-1 fam-data sources 8080 /data <",
		"bob t-bob guest-new fam-data-1 fam-data sqlite /data/guest.db <select * from guestbook\n",
	}
	if !reflect.DeepEqual(calls, want) {
		t.Fatalf("calls:\n%s", strings.Join(calls, "\n"))
	}
	if _, err := a.Run(context.Background(), "bob", "guest", Query{SQL: "  "}); err == nil {
		t.Fatal("empty query ran")
	}
	if _, err := a.Run(context.Background(), "bob", "nope", Query{SQL: "select 1"}); err == nil || !strings.Contains(err.Error(), "no running pod") {
		t.Fatal(err)
	}
}

func TestAddHelper(t *testing.T) {
	kube := fake.NewClientset(pod("guest-1", time.Minute, corev1.PodRunning, false))
	a := &Access{Kube: kube, Image: "fam.local/data:abc"}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	// The fake API never starts the container, so this ends at the context;
	// what matters is what was asked for.
	_, _ = a.ready(ctx, "bob", "guest")
	p, err := kube.CoreV1().Pods("t-bob").Get(context.Background(), "guest-1", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Spec.EphemeralContainers) != 1 {
		t.Fatalf("ephemeral containers: %+v", p.Spec.EphemeralContainers)
	}
	c := p.Spec.EphemeralContainers[0]
	if c.Name != "fam-data-1" || c.Image != "fam.local/data:abc" || c.ImagePullPolicy != corev1.PullNever {
		t.Fatalf("helper: %+v", c)
	}
	if len(c.VolumeMounts) != 1 || c.VolumeMounts[0].MountPath != "/data" || c.VolumeMounts[0].ReadOnly {
		t.Fatalf("mounts: %+v", c.VolumeMounts)
	}
}
