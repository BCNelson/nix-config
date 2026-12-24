// Package data lets family members (and their agents) look at what their
// apps have stored: the SQLite files in an app's volumes, or the Postgres it
// runs. famd adds the data helper (an ephemeral container, image built by
// the NixOS module's data-image.nix) to the app's own pod and runs queries in
// it, read-only.
//
// It works in the app's pod, not beside it, because that is the only place a
// SQLite reader is safe: inside the app's gVisor sandbox the file locks and
// the WAL's shared memory are the app's own. A pod of its own mounting the
// same volume would read without either. Postgres is then on 127.0.0.1.
//
// famd acts as fam-data in the tenant's tenant-<name>-data group, which only
// that tenant's namespace grants anything to (manifests.nix).
package data

import (
	"bytes"
	"context"
	"encoding/csv"
	"errors"
	"fmt"
	"io"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/httpstream"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/remotecommand"
	"k8s.io/client-go/util/exec"

	"fam/internal/controller"
)

const (
	user          = "fam-data"
	helperPrefix  = "fam-data"
	appContainer  = "app"
	maxOutput     = 4 << 20 // bytes read from one query's output
	DefaultLimit  = 200
	MaxLimit      = 2000
	defaultPGUser = "postgres"
	defaultPGDB   = "postgres"
)

// Access runs the data helper in tenants' pods.
type Access struct {
	Base  *rest.Config // famd's own; impersonation is added per tenant
	Image string       // the data helper image, as k3s has it imported

	// Tests replace these: Kube for the API (no impersonation), Exec for
	// running a command in a container.
	Kube kubernetes.Interface
	Exec func(ctx context.Context, tenant, ns, pod, container string, cmd []string, stdin string) (stdout, stderr string, err error)

	mu      sync.Mutex
	clients map[string]*tenantClient
}

type tenantClient struct {
	cfg  *rest.Config
	kube kubernetes.Interface
}

func (a *Access) client(tenant string) (*tenantClient, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if c, ok := a.clients[tenant]; ok {
		return c, nil
	}
	if a.Kube != nil {
		return &tenantClient{kube: a.Kube}, nil
	}
	cfg := rest.CopyConfig(a.Base)
	cfg.Impersonate = rest.ImpersonationConfig{UserName: user, Groups: []string{"tenant-" + tenant + "-data"}}
	k, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		return nil, err
	}
	if a.clients == nil {
		a.clients = map[string]*tenantClient{}
	}
	c := &tenantClient{cfg: cfg, kube: k}
	a.clients[tenant] = c
	return c, nil
}

// Source is somewhere an app keeps data.
type Source struct {
	Kind      string   `json:"kind"`                // sqlite or postgres
	File      string   `json:"file,omitempty"`      // sqlite: the file, for query_data's file
	SizeBytes int64    `json:"sizeBytes,omitempty"` // sqlite
	Databases []string `json:"databases,omitempty"` // postgres
	Note      string   `json:"note,omitempty"`
}

// Sources lists the SQLite files in the app's volumes, and its Postgres if
// it is one.
func (a *Access) Sources(ctx context.Context, tenant, app string) ([]Source, error) {
	pod, err := a.ready(ctx, tenant, app)
	if err != nil {
		return nil, err
	}
	port, mounts := appShape(pod)
	args := []string{"fam-data", "sources", port}
	for _, m := range mounts {
		args = append(args, m.MountPath)
	}
	out, stderr, err := a.run(ctx, tenant, pod, args, "")
	if err != nil {
		return nil, helperError(err, stderr)
	}
	return parseSources(out), nil
}

func parseSources(out string) []Source {
	var srcs []Source
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		f := strings.Split(line, "\t")
		switch {
		case len(f) == 3 && f[0] == "sqlite":
			n, _ := strconv.ParseInt(f[2], 10, 64)
			srcs = append(srcs, Source{Kind: "sqlite", File: f[1], SizeBytes: n})
		case len(f) == 3 && f[0] == "postgres":
			text := strings.Trim(f[2], ", ")
			l := strings.ToLower(text)
			switch {
			case f[1] == "0":
				srcs = append(srcs, Source{Kind: "postgres", Databases: strings.Split(text, ",")})
			case strings.Contains(l, "password") || strings.Contains(l, "authentication"):
				// It is a Postgres, but not one that trusts local connections.
				srcs = append(srcs, Source{Kind: "postgres",
					Note: "this Postgres wants a password, which data access doesn't support yet: " + firstLine(text)})
			case strings.Contains(text, "FATAL"):
				// A Postgres that answered, without a postgres role or database
				// (POSTGRES_USER / POSTGRES_DB set to something else).
				srcs = append(srcs, Source{Kind: "postgres",
					Note: "this Postgres refused the postgres user (say which user and database): " + fatal(text)})
			}
			// Anything else (connection refused): nothing on the port speaks Postgres.
		}
	}
	return srcs
}

// Query is one read-only query.
type Query struct {
	SQL      string
	File     string // sqlite: which file (from Sources); empty: the only one
	Database string // postgres: default postgres
	User     string // postgres: default postgres
	Limit    int    // rows; default DefaultLimit, at most MaxLimit
}

// Result is what a query returned.
type Result struct {
	Source  string     `json:"source"` // what was queried, e.g. "sqlite /data/app.db"
	Columns []string   `json:"columns"`
	Rows    [][]string `json:"rows"`
	// Text is the output of a command that doesn't print a table (.tables,
	// .schema, \d): as the database printed it.
	Text      string `json:"text,omitempty"`
	Truncated bool   `json:"truncated,omitempty"`
	Note      string `json:"note,omitempty"`
}

// Run runs q against the app's data.
func (a *Access) Run(ctx context.Context, tenant, app string, q Query) (*Result, error) {
	if strings.TrimSpace(q.SQL) == "" {
		return nil, errors.New("the query is empty")
	}
	limit := q.Limit
	if limit <= 0 {
		limit = DefaultLimit
	}
	limit = min(limit, MaxLimit)

	pod, err := a.ready(ctx, tenant, app)
	if err != nil {
		return nil, err
	}
	srcs, err := a.Sources(ctx, tenant, app)
	if err != nil {
		return nil, err
	}
	src, args, err := pick(srcs, q, appPort(pod))
	if err != nil {
		return nil, err
	}
	out, stderr, err := a.run(ctx, tenant, pod, args, strings.TrimSpace(q.SQL)+"\n")
	if err != nil {
		return nil, helperError(err, stderr)
	}
	var res *Result
	if isCommand(q.SQL) {
		res = &Result{Columns: []string{}, Rows: [][]string{}, Text: out}
		if len(out) >= maxOutput {
			res.Truncated, res.Note = true, "the output was cut off"
		}
	} else if res, err = parseCSV(out, limit); err != nil {
		return nil, err
	}
	res.Source = src
	return res, nil
}

// pick chooses what to query and the helper command for it.
func pick(srcs []Source, q Query, port string) (string, []string, error) {
	var files []string
	var pg *Source
	for i, s := range srcs {
		switch s.Kind {
		case "sqlite":
			files = append(files, s.File)
		case "postgres":
			pg = &srcs[i]
		}
	}
	if q.File != "" {
		for _, f := range files {
			if f == q.File {
				return "sqlite " + f, []string{"fam-data", "sqlite", f}, nil
			}
		}
		return "", nil, fmt.Errorf("no SQLite file %s in the app's volumes (found: %s)", q.File, orNone(files))
	}
	if pg != nil && (q.Database != "" || q.User != "" || len(files) == 0) {
		if pg.Note != "" && q.User == "" {
			return "", nil, errors.New(pg.Note)
		}
		db, u := q.Database, q.User
		if db == "" {
			db = defaultPGDB
		}
		if u == "" {
			u = defaultPGUser
		}
		return "postgres " + db, []string{"fam-data", "postgres", port, db, u}, nil
	}
	switch len(files) {
	case 0:
		return "", nil, errors.New("this app has no data to query: no SQLite files in its volumes, and it isn't a Postgres (for an app's database app, ask about that app, e.g. db)")
	case 1:
		return "sqlite " + files[0], []string{"fam-data", "sqlite", files[0]}, nil
	}
	return "", nil, fmt.Errorf("the app has several SQLite files; say which (file): %s", strings.Join(files, ", "))
}

func parseCSV(out string, limit int) (*Result, error) {
	res := &Result{Columns: []string{}, Rows: [][]string{}}
	if strings.TrimSpace(out) == "" {
		res.Note = "the query returned no rows"
		return res, nil
	}
	r := csv.NewReader(strings.NewReader(out))
	r.FieldsPerRecord = -1 // several statements give several tables
	r.LazyQuotes = true
	header, err := r.Read()
	if err != nil {
		return nil, fmt.Errorf("reading the result: %w", err)
	}
	res.Columns = header
	for {
		rec, err := r.Read()
		if err == io.EOF {
			break
		}
		if err != nil {
			// A cut-off last line (the output cap) is not worth failing for.
			res.Truncated = true
			break
		}
		if len(res.Rows) == limit {
			res.Truncated = true
			break
		}
		res.Rows = append(res.Rows, rec)
	}
	if len(out) >= maxOutput {
		res.Truncated = true
	}
	if res.Truncated {
		res.Note = fmt.Sprintf("only the first %d rows; add a LIMIT or narrow the query for others", len(res.Rows))
	}
	return res, nil
}

// ready finds the app's newest running pod, with the helper running in it.
func (a *Access) ready(ctx context.Context, tenant, app string) (*corev1.Pod, error) {
	c, err := a.client(tenant)
	if err != nil {
		return nil, err
	}
	ns := "t-" + tenant
	list, err := c.kube.CoreV1().Pods(ns).List(ctx, metav1.ListOptions{LabelSelector: controller.AppLabel + "=" + app})
	if err != nil {
		return nil, err
	}
	var pods []corev1.Pod
	for _, p := range list.Items {
		if p.Status.Phase == corev1.PodRunning && p.DeletionTimestamp == nil {
			pods = append(pods, p)
		}
	}
	if len(pods) == 0 {
		return nil, fmt.Errorf("%s has no running pod to read its data from (paused, crashing, or not deployed: see app_status)", app)
	}
	sort.Slice(pods, func(i, j int) bool { return pods[j].CreationTimestamp.Before(&pods[i].CreationTimestamp) })
	pod := &pods[0]
	if helperName(pod) != "" {
		return pod, nil
	}
	return a.addHelper(ctx, c, pod)
}

// helperName is the running data helper in the pod, if there is one.
func helperName(pod *corev1.Pod) string {
	for _, s := range pod.Status.EphemeralContainerStatuses {
		if strings.HasPrefix(s.Name, helperPrefix) && s.State.Running != nil {
			return s.Name
		}
	}
	return ""
}

func (a *Access) addHelper(ctx context.Context, c *tenantClient, pod *corev1.Pod) (*corev1.Pod, error) {
	_, mounts := appShape(pod)
	// Ephemeral containers can't be removed or restarted, only added: a new
	// name each time one has stopped (the pod's next deploy clears them).
	name := fmt.Sprintf("%s-%d", helperPrefix, len(pod.Spec.EphemeralContainers)+1)
	no := false
	pod = pod.DeepCopy()
	pod.Spec.EphemeralContainers = append(pod.Spec.EphemeralContainers, corev1.EphemeralContainer{
		EphemeralContainerCommon: corev1.EphemeralContainerCommon{
			Name:            name,
			Image:           a.Image,
			ImagePullPolicy: corev1.PullNever,
			Command:         []string{"fam-data", "idle"},
			VolumeMounts:    mounts,
			SecurityContext: &corev1.SecurityContext{
				AllowPrivilegeEscalation: &no,
				SeccompProfile:           &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault},
			},
		},
	})
	if _, err := c.kube.CoreV1().Pods(pod.Namespace).UpdateEphemeralContainers(ctx, pod.Name, pod, metav1.UpdateOptions{}); err != nil {
		return nil, fmt.Errorf("adding the data helper to %s: %w", pod.Name, err)
	}
	deadline := time.Now().Add(45 * time.Second)
	for time.Now().Before(deadline) {
		p, err := c.kube.CoreV1().Pods(pod.Namespace).Get(ctx, pod.Name, metav1.GetOptions{})
		if err != nil {
			return nil, err
		}
		if helperName(p) != "" {
			return p, nil
		}
		for _, s := range p.Status.EphemeralContainerStatuses {
			if s.Name == name && s.State.Terminated != nil {
				return nil, fmt.Errorf("the data helper stopped in %s: %s %s", pod.Name, s.State.Terminated.Reason, s.State.Terminated.Message)
			}
			if s.Name == name && s.State.Waiting != nil && s.State.Waiting.Reason != "" && s.State.Waiting.Reason != "ContainerCreating" {
				return nil, fmt.Errorf("the data helper can't start in %s: %s %s", pod.Name, s.State.Waiting.Reason, s.State.Waiting.Message)
			}
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(300 * time.Millisecond):
		}
	}
	return nil, fmt.Errorf("the data helper didn't start in %s within 45s", pod.Name)
}

// appShape is the app container's port (for Postgres) and volume mounts.
func appShape(pod *corev1.Pod) (string, []corev1.VolumeMount) {
	for _, c := range pod.Spec.Containers {
		if c.Name != appContainer {
			continue
		}
		var mounts []corev1.VolumeMount
		for _, m := range c.VolumeMounts {
			// Read-write: a SQLite reader may need to create the -shm file.
			// The helper opens databases read-only.
			mounts = append(mounts, corev1.VolumeMount{Name: m.Name, MountPath: m.MountPath})
		}
		port := "-"
		if len(c.Ports) > 0 {
			port = strconv.Itoa(int(c.Ports[0].ContainerPort))
		}
		return port, mounts
	}
	return "-", nil
}

func appPort(pod *corev1.Pod) string { p, _ := appShape(pod); return p }

func (a *Access) run(ctx context.Context, tenant string, pod *corev1.Pod, cmd []string, stdin string) (string, string, error) {
	name := helperName(pod)
	if a.Exec != nil {
		return a.Exec(ctx, tenant, pod.Namespace, pod.Name, name, cmd, stdin)
	}
	c, err := a.client(tenant)
	if err != nil {
		return "", "", err
	}
	req := c.kube.CoreV1().RESTClient().Post().Resource("pods").Namespace(pod.Namespace).Name(pod.Name).
		SubResource("exec").VersionedParams(&corev1.PodExecOptions{
		Container: name, Command: cmd, Stdin: stdin != "", Stdout: true, Stderr: true,
	}, scheme.ParameterCodec)
	ws, err := remotecommand.NewWebSocketExecutor(c.cfg, "GET", req.URL().String())
	if err != nil {
		return "", "", err
	}
	spdy, err := remotecommand.NewSPDYExecutor(c.cfg, "POST", req.URL())
	if err != nil {
		return "", "", err
	}
	ex, err := remotecommand.NewFallbackExecutor(ws, spdy, httpstream.IsUpgradeFailure)
	if err != nil {
		return "", "", err
	}
	ctx, cancel := context.WithTimeout(ctx, 40*time.Second)
	defer cancel()
	var out, errOut capped
	out.max, errOut.max = maxOutput, 64<<10
	opts := remotecommand.StreamOptions{Stdout: &out, Stderr: &errOut}
	if stdin != "" {
		opts.Stdin = strings.NewReader(stdin)
	}
	err = ex.StreamWithContext(ctx, opts)
	if errors.Is(err, errFull) || (err != nil && out.full) {
		err = nil // enough rows; the helper is told by the closed stream
	}
	return out.String(), errOut.String(), err
}

var errFull = errors.New("output limit reached")

// capped keeps the first max bytes and then refuses more, which ends the
// stream: a SELECT * on a big table stops early instead of filling memory.
type capped struct {
	bytes.Buffer
	max  int
	full bool
}

func (c *capped) Write(p []byte) (int, error) {
	if room := c.max - c.Len(); len(p) > room {
		c.Buffer.Write(p[:max(room, 0)])
		c.full = true
		return max(room, 0), errFull
	}
	return c.Buffer.Write(p)
}

// helperError turns the helper's failure into what to tell the person: the
// database's own message (a typo in the SQL, a missing table) where there
// is one.
func helperError(err error, stderr string) error {
	msg := strings.TrimSpace(stderr)
	var code exec.CodeExitError
	if errors.As(err, &code) {
		switch {
		case code.Code == 124:
			return errors.New("the query took longer than 30 seconds and was stopped")
		case msg != "":
			return errors.New(msg)
		}
		return fmt.Errorf("the query failed (exit %d)", code.Code)
	}
	if msg != "" {
		return fmt.Errorf("%v: %s", err, msg)
	}
	return err
}

// isCommand: the query is a sqlite3 dot-command or a psql backslash
// command, which print text rather than CSV.
func isCommand(sql string) bool {
	s := strings.TrimSpace(sql)
	return strings.HasPrefix(s, ".") || strings.HasPrefix(s, `\`)
}

func fatal(s string) string {
	if _, after, ok := strings.Cut(s, "FATAL:"); ok {
		return strings.TrimSpace(firstLine(after))
	}
	return firstLine(s)
}

func firstLine(s string) string { l, _, _ := strings.Cut(s, ","); return strings.TrimSpace(l) }

func orNone(s []string) string {
	if len(s) == 0 {
		return "none"
	}
	return strings.Join(s, ", ")
}
