package controller

import (
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
)

func app(spec Spec) *App {
	return &App{Name: "recipes", Namespace: "t-carter", Tenant: "carter", UID: "u1", Spec: spec}
}

func mustRender(t *testing.T, a *App) *Rendered {
	t.Helper()
	if err := a.normalize("apps.test"); err != nil {
		t.Fatal(err)
	}
	r, err := Render(a, "local-path")
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestDefaults(t *testing.T) {
	r := mustRender(t, app(Spec{Image: "img@sha256:abc"}))
	d := r.Deployment
	pod := d.Spec.Template.Spec
	c := pod.Containers[0]

	if *pod.RuntimeClassName != "gvisor" || *pod.AutomountServiceAccountToken {
		t.Fatal("pods must run under gVisor without a service account token")
	}
	if *d.Spec.Replicas != 1 || c.Ports[0].ContainerPort != 8080 {
		t.Fatalf("defaults: replicas %d port %d", *d.Spec.Replicas, c.Ports[0].ContainerPort)
	}
	if d.Spec.Strategy.Type != appsv1.RollingUpdateDeploymentStrategyType ||
		d.Spec.Strategy.RollingUpdate.MaxUnavailable.IntValue() != 0 {
		t.Fatal("stateless apps surge: new pod up before the old goes")
	}
	if c.ReadinessProbe.PeriodSeconds != 1 || c.StartupProbe.PeriodSeconds != 1 {
		t.Fatal("probes must run every second for fast deploys")
	}
	if got := r.Ingress.Spec.Rules[0].Host; got != "recipes-carter.apps.test" {
		t.Fatalf("host %q", got)
	}
	if *r.Ingress.Spec.IngressClassName != "fam" {
		t.Fatal("ingress class")
	}
	if len(d.OwnerReferences) != 1 || d.OwnerReferences[0].Kind != "FamilyApp" {
		t.Fatal("deployment must be owned by the FamilyApp")
	}
	if c.Env[len(c.Env)-1].Name != "PORT" {
		t.Fatal("PORT is always set")
	}
}

func TestTCPHealthCheck(t *testing.T) {
	r := mustRender(t, app(Spec{Image: "redis@sha256:abc", Port: 6379, Access: AccessPrivate, HealthCheck: HealthTCP}))
	c := r.Deployment.Spec.Template.Spec.Containers[0]
	for _, p := range []*corev1.Probe{c.StartupProbe, c.ReadinessProbe, c.LivenessProbe} {
		if p.TCPSocket == nil || p.HTTPGet != nil || p.TCPSocket.Port.IntValue() != 6379 {
			t.Fatalf("tcp health check: %+v", p.ProbeHandler)
		}
	}
	if ps := r.Service.Spec.Ports; len(ps) != 2 || ps[0].Port != 80 || ps[1].Port != 6379 {
		t.Fatalf("service ports: %+v", ps)
	}
	if http := mustRender(t, app(Spec{Image: "i"})).Deployment.Spec.Template.Spec.Containers[0].ReadinessProbe; http.HTTPGet == nil || http.HTTPGet.Path != "/" {
		t.Fatalf("http stays the default: %+v", http.ProbeHandler)
	}
}

func TestVolumesRecreateAndAreNotOwned(t *testing.T) {
	r := mustRender(t, app(Spec{Image: "img", Volumes: []Volume{{Name: "data", Path: "/data", Size: "1Gi"}}}))
	if r.Deployment.Spec.Strategy.Type != appsv1.RecreateDeploymentStrategyType {
		t.Fatal("apps with volumes must not run two copies at once")
	}
	if len(r.Volumes) != 1 || r.Volumes[0].Name != "recipes-data" {
		t.Fatalf("volumes %+v", r.Volumes)
	}
	if len(r.Volumes[0].OwnerReferences) != 0 {
		t.Fatal("deleting an app must not delete its data")
	}
}

func TestPrivateHasNoIngress(t *testing.T) {
	r := mustRender(t, app(Spec{Image: "img", Access: AccessPrivate}))
	if r.Ingress != nil {
		t.Fatal("private apps get no ingress")
	}
}

func TestEnvOrderIsStable(t *testing.T) {
	env := map[string]string{"B": "2", "A": "1", "C": "3"}
	first := mustRender(t, app(Spec{Image: "img", Env: env})).Deployment.Spec.Template
	for range 20 {
		again := mustRender(t, app(Spec{Image: "img", Env: env})).Deployment.Spec.Template
		if !equality.Semantic.DeepEqual(first, again) {
			t.Fatal("same spec must render the same pod template, or every reconcile rolls pods")
		}
	}
}

func TestNormalizeErrors(t *testing.T) {
	cases := map[string]*App{
		"no image":   app(Spec{}),
		"bad access": app(Spec{Image: "i", Access: "family"}),
		"dup volume": app(Spec{Image: "i", Volumes: []Volume{{Name: "a"}, {Name: "a"}}}),
		"tcp public": app(Spec{Image: "i", HealthCheck: HealthTCP}),
		"tcp path":   app(Spec{Image: "i", HealthCheck: HealthTCP, Access: AccessPrivate, HealthPath: "/x"}),
		"bad check":  app(Spec{Image: "i", HealthCheck: "grpc"}),
		"two on one volume": app(Spec{Image: "i", Replicas: ptr(int32(2)),
			Volumes: []Volume{{Name: "a", Path: "/a", Size: "1Gi"}}}),
		"not tenant": {Name: "x", Namespace: "default", Spec: Spec{Image: "i"}},
	}
	for name, a := range cases {
		if err := a.normalize("apps.test"); err == nil {
			t.Errorf("%s: expected an error", name)
		}
	}
}

func TestPodFailure(t *testing.T) {
	a := app(Spec{Image: "i"})
	_ = a.normalize("apps.test")
	crash := &corev1.Pod{Status: corev1.PodStatus{ContainerStatuses: []corev1.ContainerStatus{{
		Name:                 "app",
		State:                corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff"}},
		LastTerminationState: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{ExitCode: 3, Reason: "Error"}},
	}}}}
	if got := podFailure(crash, a); got != "container app: CrashLoopBackOff (last exit code 3)" {
		t.Fatalf("crash: %q", got)
	}
	oom := &corev1.Pod{Status: corev1.PodStatus{ContainerStatuses: []corev1.ContainerStatus{{
		Name:                 "app",
		LastTerminationState: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{Reason: "OOMKilled"}},
	}}}}
	if got := podFailure(oom, a); got == "" {
		t.Fatal("OOMKilled must be a failure")
	}
	starting := &corev1.Pod{Status: corev1.PodStatus{ContainerStatuses: []corev1.ContainerStatus{{
		Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "ContainerCreating"}},
	}}}}
	if got := podFailure(starting, a); got != "" {
		t.Fatalf("starting is not failing: %q", got)
	}
	unsched := &corev1.Pod{Status: corev1.PodStatus{Conditions: []corev1.PodCondition{{
		Type: corev1.PodScheduled, Status: corev1.ConditionFalse, Reason: corev1.PodReasonUnschedulable, Message: "Insufficient memory",
	}}}}
	if got := podFailure(unsched, a); got != "can't be scheduled: Insufficient memory" {
		t.Fatalf("unschedulable: %q", got)
	}
}

func TestObjectsStripServerFields(t *testing.T) {
	objs, err := mustRender(t, app(Spec{Image: "img"})).Objects()
	if err != nil {
		t.Fatal(err)
	}
	for _, o := range objs {
		if ts := o.GetCreationTimestamp(); !ts.IsZero() {
			t.Fatalf("%s carries a creationTimestamp", o.GetName())
		}
	}
}
