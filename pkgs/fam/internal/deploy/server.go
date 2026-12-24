package deploy

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// Event is one line of a deploy's progress stream (NDJSON).
type Event struct {
	T       float64 `json:"t"` // seconds since the request arrived
	Stage   string  `json:"stage"`
	App     string  `json:"app,omitempty"`
	Message string  `json:"message,omitempty"`
	Detail  string  `json:"detail,omitempty"`
	URL     string  `json:"url,omitempty"`
	Result  string  `json:"result,omitempty"` // on the final "done" event: succeeded | failed
}

// Server handles CI deploys.
type Server struct {
	Verifier    *Verifier
	Registry    Registry
	Applier     *Applier
	Kube        kubernetes.Interface
	WorkDir     string
	BuilderPort int
	Timeout     time.Duration
	Log         *slog.Logger
	// Metrics, optional.
	Observe func(tenant, result string, seconds float64)
}

func (s *Server) Routes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/deploy", s.deploy)
}

func (s *Server) deploy(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	raw, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		http.Error(w, "missing bearer token (a Forgejo Actions ID token)", http.StatusUnauthorized)
		return
	}
	claims, err := s.Verifier.Verify(r.Context(), raw)
	if err != nil {
		code := http.StatusUnauthorized
		if !errors.Is(err, ErrUnauthorized) {
			code = http.StatusBadGateway
		}
		http.Error(w, err.Error(), code)
		return
	}
	tenant := claims.RepositoryOwner
	log := s.Log.With("repo", claims.Repository, "sha", claims.SHA[:min(12, len(claims.SHA))])

	// From here on the answer is a stream; HTTP status is always 200 and
	// the final event carries the result.
	// Progress streams back while the upload is still being read; without
	// this the HTTP/1 server closes the body at the first response write.
	_ = http.NewResponseController(w).EnableFullDuplex()
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	var mu sync.Mutex
	enc := json.NewEncoder(w)
	flusher, _ := w.(http.Flusher)
	emit := func(e Event) {
		e.T = float64(time.Since(start).Milliseconds()) / 1000
		mu.Lock()
		defer mu.Unlock()
		_ = enc.Encode(e) // a gone client does not stop the deploy
		if flusher != nil {
			flusher.Flush()
		}
	}
	// The deploy outlives a dropped connection: CI may retry, but a half
	// applied state is worse than finishing.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), s.Timeout)
	defer cancel()

	result := "failed"
	defer func() {
		if s.Observe != nil {
			s.Observe(tenant, result, time.Since(start).Seconds())
		}
		log.Info("deploy finished", "result", result, "seconds", time.Since(start).Seconds())
	}()
	fail := func(app string, err error) {
		emit(Event{Stage: "failed", App: app, Message: err.Error()})
		emit(Event{Stage: "done", Result: "failed"})
	}

	emit(Event{Stage: "accepted", Message: fmt.Sprintf("%s@%s for tenant %s", claims.Repository, claims.SHA, tenant)})
	log.Info("deploy accepted", "run", claims.Run())

	work, err := os.MkdirTemp(s.WorkDir, "deploy-")
	if err != nil {
		fail("", err)
		return
	}
	defer os.RemoveAll(work)
	repo := work + "/repo"
	if err := os.Mkdir(repo, 0o755); err != nil {
		fail("", err)
		return
	}
	if err := Extract(bufio.NewReader(io.LimitReader(r.Body, MaxContextBytes)), repo); err != nil {
		fail("", fmt.Errorf("unpacking the repository: %w", err))
		return
	}
	emit(Event{Stage: "received"})

	apps, err := LoadAppFiles(repo, claims.RepoName())
	if err != nil {
		fail("", err)
		return
	}

	builder := ""
	gens := make([]int64, len(apps))
	for i := range apps {
		af := &apps[i]
		image := af.Image
		if af.Build != nil {
			if builder == "" {
				if builder, err = s.builderAddr(ctx, tenant); err != nil {
					fail(af.Name, err)
					return
				}
			}
			emit(Event{Stage: "build", App: af.Name, Message: "building " + af.Build.Context + "/" + af.Build.Dockerfile})
			res, err := BuildImage(ctx, s.Registry, builder, tenant, af, repo, claims.SHA, emit)
			if err != nil {
				fail(af.Name, err)
				return
			}
			image = res.Image
			msg := "pushed"
			if res.Reused {
				msg = "inputs unchanged: reusing the image"
			}
			emit(Event{Stage: "image", App: af.Name, Message: msg, Detail: image})
		}
		gen, err := s.Applier.Apply(ctx, tenant, af, image, claims)
		if err != nil {
			fail(af.Name, err)
			return
		}
		emit(Event{Stage: "applied", App: af.Name, Message: fmt.Sprintf("generation %d", gen)})
		gens[i] = gen
	}

	// Wait for every app; report the first failure with its pod's logs.
	var urls []string
	for i := range apps {
		af := &apps[i]
		url, err := s.Applier.Wait(ctx, tenant, af.Name, gens[i], emit)
		if err != nil {
			if logs := s.failingPodLogs(ctx, tenant, af.Name); logs != "" {
				err = fmt.Errorf("%w\n%s", err, logs)
			}
			fail(af.Name, err)
			return
		}
		emit(Event{Stage: "live", App: af.Name, URL: url})
		if url != "" {
			urls = append(urls, url)
		}
	}
	result = "succeeded"
	emit(Event{Stage: "done", Result: result, Message: strings.Join(urls, " ")})
}

// builderAddr finds the tenant's BuildKit Service.
func (s *Server) builderAddr(ctx context.Context, tenant string) (string, error) {
	svc, err := s.Kube.CoreV1().Services("b-"+tenant).Get(ctx, "buildkitd", metav1.GetOptions{})
	if err != nil {
		return "", fmt.Errorf("the tenant's builder is not available: %w", err)
	}
	return fmt.Sprintf("tcp://%s:%d", svc.Spec.ClusterIP, s.BuilderPort), nil
}

// failingPodLogs returns the tail of the most-restarted pod's previous
// (or current) container log.
func (s *Server) failingPodLogs(ctx context.Context, tenant, app string) string {
	ns := "t-" + tenant
	pods, err := s.Kube.CoreV1().Pods(ns).List(ctx, metav1.ListOptions{LabelSelector: "fam.nel.family/app=" + app})
	if err != nil || len(pods.Items) == 0 {
		return ""
	}
	sort.Slice(pods.Items, func(i, j int) bool { return restarts(&pods.Items[i]) > restarts(&pods.Items[j]) })
	p := pods.Items[0]
	tail := int64(30)
	opts := &corev1.PodLogOptions{Container: "app", TailLines: &tail, Previous: restarts(&p) > 0}
	b, err := s.Kube.CoreV1().Pods(ns).GetLogs(p.Name, opts).DoRaw(ctx)
	if err != nil || len(strings.TrimSpace(string(b))) == 0 {
		return ""
	}
	return fmt.Sprintf("last log lines of %s:\n  %s", p.Name, strings.ReplaceAll(strings.TrimRight(string(b), "\n"), "\n", "\n  "))
}

func restarts(p *corev1.Pod) int32 {
	var n int32
	for _, c := range p.Status.ContainerStatuses {
		n += c.RestartCount
	}
	return n
}
