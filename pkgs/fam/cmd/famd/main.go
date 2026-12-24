// famd is the family cluster's front door. This version serves CI deploys
// (POST /v1/deploy) and the fam-deploy binary CI jobs download; the MCP
// server and the CLI's API come next.
//
// Like fam-controller it runs on the host as its own service account
// (famd), whose only real power is impersonating fam-ci in a tenant's
// deploy group.
package main

import (
	"flag"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"

	"fam/internal/deploy"
)

func main() {
	var (
		listen      = flag.String("listen", "127.0.0.1:8490", "listen address (nginx proxies to it)")
		server      = flag.String("server", "https://127.0.0.1:6443", "Kubernetes API server")
		tokenFile   = flag.String("token-file", "", "service account token")
		caFile      = flag.String("ca-file", "", "cluster CA certificate")
		issuer      = flag.String("ci-issuer", "", "Forgejo Actions OIDC issuer (https://<forgejo>/api/actions)")
		audience    = flag.String("ci-audience", "", "audience CI tokens must carry (famd's public URL)")
		branch      = flag.String("branch", "main", "the branch that deploys")
		tenants     = flag.String("tenants", "", "comma-separated tenant names (= Forgejo orgs)")
		pushHost    = flag.String("registry", "10.43.0.81:5000", "registry famd pushes to")
		pullHost    = flag.String("registry-name", "registry.fam.internal", "registry name pods pull from")
		builderPort = flag.Int("builder-port", 1234, "BuildKit port in each b-<tenant> namespace")
		workDir     = flag.String("work-dir", "/var/lib/famd/work", "scratch space for uploaded repositories")
		famDeploy   = flag.String("fam-deploy", "", "fam-deploy binary served at /fam-deploy")
		timeout     = flag.Duration("timeout", 15*time.Minute, "longest a deploy may take")
	)
	flag.Parse()
	log := slog.New(slog.NewTextHandler(os.Stderr, nil))
	if *issuer == "" || *audience == "" || *tokenFile == "" || *caFile == "" || *tenants == "" {
		log.Error("--ci-issuer, --ci-audience, --token-file, --ca-file and --tenants are required")
		os.Exit(2)
	}

	cfg := &rest.Config{
		Host:            *server,
		BearerTokenFile: *tokenFile,
		TLSClientConfig: rest.TLSClientConfig{CAFile: *caFile},
		QPS:             50,
		Burst:           100,
		WarningHandler:  rest.NoWarnings{},
	}
	kube, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		log.Error("kubernetes client", "err", err)
		os.Exit(1)
	}
	set := map[string]bool{}
	for _, t := range strings.Split(*tenants, ",") {
		if t = strings.TrimSpace(t); t != "" {
			set[t] = true
		}
	}
	if err := os.MkdirAll(*workDir, 0o700); err != nil {
		log.Error("work dir", "err", err)
		os.Exit(1)
	}

	deploys := prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "famd_deploy_seconds",
		Help:    "Seconds from a CI deploy request to its result.",
		Buckets: []float64{2, 5, 10, 15, 20, 25, 30, 45, 60, 120, 300, 600},
	}, []string{"tenant", "result"})
	prometheus.MustRegister(deploys)

	srv := &deploy.Server{
		Verifier: &deploy.Verifier{Issuer: *issuer, Audience: *audience, Branch: *branch, Tenants: set},
		Registry: deploy.Registry{PushHost: *pushHost, PullHost: *pullHost},
		Applier:  &deploy.Applier{Base: cfg},
		Kube:     kube, WorkDir: *workDir, BuilderPort: *builderPort, Timeout: *timeout, Log: log,
		Observe: func(tenant, result string, s float64) { deploys.WithLabelValues(tenant, result).Observe(s) },
	}
	mux := http.NewServeMux()
	srv.Routes(mux)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("ok\n")) })
	mux.Handle("GET /metrics", promhttp.Handler())
	if *famDeploy != "" {
		mux.HandleFunc("GET /fam-deploy", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/octet-stream")
			http.ServeFile(w, r, *famDeploy)
		})
	}

	log.Info("listening", "addr", *listen, "tenants", *tenants)
	hs := &http.Server{Addr: *listen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	if err := hs.ListenAndServe(); err != nil {
		log.Error("serve", "err", err)
		os.Exit(1)
	}
}
