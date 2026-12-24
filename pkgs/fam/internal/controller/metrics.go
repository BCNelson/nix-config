package controller

import (
	"github.com/prometheus/client_golang/prometheus"
	"sigs.k8s.io/controller-runtime/pkg/metrics"
)

// Metrics the controller exports on its metrics endpoint.
type Metrics struct {
	// From the controller first seeing a new generation to the app being
	// live: the cluster's share of a deploy (the build happens before).
	RolloutSeconds *prometheus.HistogramVec
}

func NewMetrics() *Metrics {
	m := &Metrics{
		RolloutSeconds: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name:    "fam_rollout_seconds",
			Help:    "Seconds from a FamilyApp generation being seen to the app being live.",
			Buckets: []float64{1, 2, 3, 5, 8, 10, 15, 20, 30, 45, 60, 120, 300},
		}, []string{"namespace"}),
	}
	metrics.Registry.MustRegister(m.RolloutSeconds)
	return m
}
