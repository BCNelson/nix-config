// famd is the family cluster's front door. This version serves CI deploys
// (POST /v1/deploy) and the fam-deploy binary CI jobs download; the MCP
// server and the CLI's API come next.
//
// Like fam-controller it runs on the host as its own service account
// (famd), whose only real power is impersonating fam-ci in a tenant's
// deploy group.
package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"

	"fam/internal/deploy"
	"fam/internal/gateway"
	"fam/internal/portal"
)

// version is set at build time (-X main.version=...).
var version = "dev"

func parseMembers(s string) map[string][]string {
	out := map[string][]string{}
	for _, part := range strings.Split(s, ";") {
		t, users, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok || t == "" {
			continue
		}
		for _, u := range strings.Split(users, ",") {
			if u = strings.TrimSpace(u); u != "" {
				out[t] = append(out[t], u)
			}
		}
	}
	return out
}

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
		cliDir      = flag.String("cli-dir", "", "directory of fam CLI builds (fam-<os>-<arch>[.exe]) served at /download/")
		timeout     = flag.Duration("timeout", 15*time.Minute, "longest a deploy may take")

		domain      = flag.String("domain", "", "apps domain (FamilyApps' default hosts end in it)")
		publicURL   = flag.String("public-url", "", "famd's public URL (default: --ci-audience)")
		oidcIssuer  = flag.String("oidc-issuer", "", "Authentik issuer of the fam application")
		oidcClient  = flag.String("oidc-client-id", "fam", "Authentik client id (a public client: no secret)")
		loginGroup  = flag.String("login-group", "fam-users", "Authentik group required to sign in to family apps")
		authzListen = flag.String("authz-listen", "", "address Traefik's forwardAuth reaches (empty: no sign-in gateway)")
		keyFile     = flag.String("key-file", "/var/lib/famd/signing-key.pem", "famd's signing key (created if missing)")
		insecure    = flag.Bool("insecure-cookies", false, "drop the Secure flag on cookies (plain-HTTP tests only)")
		members     = flag.String("tenant-members", "", "who belongs to each tenant: tenant=user1,user2;tenant2=user3")
		forgejoURL  = flag.String("forgejo-url", "https://git.bcnelson.dev", "Forgejo, for the CLI's git credentials")
		forgejoAud  = flag.String("forgejo-audience", "https://git.bcnelson.dev", "base of the Forgejo JWT audiences famd signs: <base>/fam/<user>, one Authorized Integration per member")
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
	if *publicURL == "" {
		*publicURL = *audience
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

	if *authzListen != "" {
		if *domain == "" || *oidcIssuer == "" {
			log.Error("--authz-listen needs --domain and --oidc-issuer")
			os.Exit(2)
		}
		keys, err := gateway.LoadKeys(*keyFile, strings.TrimRight(*publicURL, "/"))
		if err != nil {
			log.Error("signing key", "err", err)
			os.Exit(1)
		}
		dyn, err := dynamic.NewForConfig(cfg)
		if err != nil {
			log.Error("dynamic client", "err", err)
			os.Exit(1)
		}
		apps := &gateway.Apps{Domain: *domain, Log: log}
		apps.Watch(context.Background(), dyn)
		sso := &gateway.SSO{
			Keys: keys, PublicURL: strings.TrimRight(*publicURL, "/"), Issuer: *oidcIssuer, ClientID: *oidcClient,
			LoginGroup: *loginGroup, Apps: apps, Secure: !*insecure, Log: log,
		}
		sso.Routes(mux)
		oauth := &gateway.OAuth{SSO: sso}
		oauth.Routes(mux)
		(&portal.Portal{
			OAuth: oauth, Kube: kube, Dynamic: dyn, Members: parseMembers(*members),
			ForgejoURL: *forgejoURL, ForgejoAudience: *forgejoAud, Domain: *domain, Version: version,
		}).Routes(mux)
		amux := http.NewServeMux()
		amux.HandleFunc("GET /v1/authz", func(w http.ResponseWriter, r *http.Request) {
			if !apps.Synced() {
				// Never guess: until famd knows every app's policy, nothing
				// gets through.
				http.Error(w, "starting up", http.StatusServiceUnavailable)
				return
			}
			sso.Authz(w, r)
		})
		go func() {
			as := &http.Server{Addr: *authzListen, Handler: amux, ReadHeaderTimeout: 5 * time.Second}
			log.Info("sign-in gateway listening", "addr", *authzListen)
			if err := as.ListenAndServe(); err != nil {
				log.Error("authz", "err", err)
				os.Exit(1)
			}
		}()
	}
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("ok\n")) })
	mux.Handle("GET /metrics", promhttp.Handler())
	if *famDeploy != "" {
		mux.HandleFunc("GET /fam-deploy", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/octet-stream")
			http.ServeFile(w, r, *famDeploy)
		})
	}

	if *cliDir != "" {
		files := http.StripPrefix("/download/", http.FileServer(http.Dir(*cliDir)))
		mux.Handle("GET /download/{file}", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if !strings.HasPrefix(r.PathValue("file"), "fam-") {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", "application/octet-stream")
			w.Header().Set("Content-Disposition", "attachment")
			files.ServeHTTP(w, r)
		}))
		mux.HandleFunc("GET /install.sh", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/x-shellscript")
			_, _ = fmt.Fprintf(w, installScript, strings.TrimRight(*publicURL, "/"))
		})
	}

	log.Info("listening", "addr", *listen, "tenants", *tenants)
	hs := &http.Server{Addr: *listen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	if err := hs.ListenAndServe(); err != nil {
		log.Error("serve", "err", err)
		os.Exit(1)
	}
}

// installScript puts fam in ~/.local/bin (macOS and Linux). Windows people
// download fam-windows-amd64.exe from /download/ instead.
const installScript = `#!/bin/sh
set -eu
server=%s
os=$(uname -s | tr A-Z a-z)
case $(uname -m) in x86_64|amd64) arch=amd64 ;; arm64|aarch64) arch=arm64 ;; *) echo "fam: unsupported CPU $(uname -m)" >&2; exit 1 ;; esac
dir=${FAM_INSTALL_DIR:-$HOME/.local/bin}
mkdir -p "$dir"
curl -fsSL "$server/download/fam-$os-$arch" -o "$dir/fam.tmp"
chmod +x "$dir/fam.tmp" && mv "$dir/fam.tmp" "$dir/fam"
echo "Installed $dir/fam. Next: fam login"
case ":$PATH:" in *":$dir:"*) ;; *) echo "(add $dir to your PATH)" ;; esac
`
