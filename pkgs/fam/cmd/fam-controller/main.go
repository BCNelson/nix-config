// fam-controller runs FamilyApps on the family cluster.
//
// It runs on the host (not in the cluster), as its own Kubernetes service
// account: the systemd unit hands it that account's token and the cluster CA.
// Running on the host is what lets the live check reach Traefik's ClusterIP
// the same way nginx does.
package main

import (
	"flag"
	"net/http"
	"os"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	"fam/internal/controller"
)

func main() {
	var (
		server       = flag.String("server", "https://127.0.0.1:6443", "Kubernetes API server")
		tokenFile    = flag.String("token-file", "", "service account token")
		caFile       = flag.String("ca-file", "", "cluster CA certificate")
		domain       = flag.String("domain", "", "apps domain (<app>-<tenant>.<domain>)")
		ingressAddr  = flag.String("ingress-addr", "10.43.0.80:80", "Traefik's Service address")
		storageClass = flag.String("storage-class", "local-path", "storage class for app volumes")
		metricsAddr  = flag.String("metrics-addr", "127.0.0.1:9480", "metrics listen address")
		probeAddr    = flag.String("health-addr", "127.0.0.1:9481", "health probe listen address")
	)
	opts := zap.Options{}
	opts.BindFlags(flag.CommandLine)
	flag.Parse()
	ctrl.SetLogger(zap.New(zap.UseFlagOptions(&opts)))
	setupLog := ctrl.Log.WithName("setup")

	if *domain == "" || *tokenFile == "" || *caFile == "" {
		setupLog.Info("--domain, --token-file and --ca-file are required")
		os.Exit(2)
	}

	cfg := &rest.Config{
		Host:            *server,
		BearerTokenFile: *tokenFile,
		TLSClientConfig: rest.TLSClientConfig{CAFile: *caFile},
		QPS:             50,
		Burst:           100,
		// Every apply of a tenant Deployment draws the namespace's
		// "restricted" Pod Security warning (baseline is what is enforced);
		// logged twice a second during a rollout it buries everything else.
		WarningHandler: rest.NoWarnings{},
	}

	scheme := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(scheme); err != nil {
		setupLog.Error(err, "scheme")
		os.Exit(1)
	}

	mgr, err := ctrl.NewManager(cfg, ctrl.Options{
		Scheme:                 scheme,
		Metrics:                metricsserver.Options{BindAddress: *metricsAddr},
		HealthProbeBindAddress: *probeAddr,
	})
	if err != nil {
		setupLog.Error(err, "manager")
		os.Exit(1)
	}

	r := &controller.Reconciler{
		Client:       mgr.GetClient(),
		Domain:       *domain,
		StorageClass: *storageClass,
		IngressAddr:  *ingressAddr,
		HTTP: &http.Client{
			Timeout: 2 * time.Second,
			// A redirect answers the check; following it would leave the
			// cluster (https://...).
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
		Metrics: controller.NewMetrics(),
	}
	if err := r.SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "controller")
		os.Exit(1)
	}
	_ = mgr.AddHealthzCheck("ping", healthz.Ping)
	_ = mgr.AddReadyzCheck("ping", healthz.Ping)

	setupLog.Info("starting", "domain", *domain)
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		setupLog.Error(err, "manager stopped")
		os.Exit(1)
	}
}
