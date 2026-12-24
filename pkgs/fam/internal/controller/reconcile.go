package controller

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"
)

var GVK = schema.GroupVersionKind{Group: Group, Version: Version, Kind: Kind}

// Reasons on the Ready condition. Ready is True only for Live and Paused.
const (
	ReasonInvalid    = "Invalid"    // the spec, or an object it renders, was rejected
	ReasonRollingOut = "RollingOut" // new pods starting
	ReasonFailed     = "RolloutFailed"
	ReasonRouting    = "WaitingForIngress" // pods ready, URL not answering yet
	ReasonLive       = "Live"
	ReasonPaused     = "Paused"
)

type Reconciler struct {
	client.Client
	Domain       string
	StorageClass string
	// IngressAddr is Traefik's Service address (host:port); the live check
	// goes through it with the app's Host header, the same path nginx uses.
	IngressAddr string
	HTTP        *http.Client
	Metrics     *Metrics

	// When each app's rollout first looked finished (generation -> time);
	// Live waits routerSettle past it. In memory: a restart only repeats
	// the wait.
	mu      sync.Mutex
	settled map[types.NamespacedName]settle
}

type settle struct {
	gen   int64
	since time.Time
}

// routerSettle covers Traefik's providersThrottleDuration (500ms) plus its
// reload: until then it may still route to a pod that just went away.
const routerSettle = time.Second

// settledFor reports whether gen has looked finished for routerSettle.
func (r *Reconciler) settledFor(key types.NamespacedName, gen int64, finished bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.settled == nil {
		r.settled = map[types.NamespacedName]settle{}
	}
	s, ok := r.settled[key]
	if !finished {
		delete(r.settled, key)
		return false
	}
	if !ok || s.gen != gen {
		r.settled[key] = settle{gen: gen, since: time.Now()}
		return false
	}
	return time.Since(s.since) >= routerSettle
}

// Status mirrors the CRD's status.
type Status struct {
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	URL                string             `json:"url,omitempty"`
	Image              string             `json:"image,omitempty"`
	GitSHA             string             `json:"gitSha,omitempty"`
	ReadyReplicas      int32              `json:"readyReplicas,omitempty"`
	RolloutStartedAt   *metav1.Time       `json:"rolloutStartedAt,omitempty"`
	LiveAt             *metav1.Time       `json:"liveAt,omitempty"`
	RolloutSeconds     string             `json:"rolloutSeconds,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
}

func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(GVK)
	if err := r.Get(ctx, req.NamespacedName, u); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	if u.GetDeletionTimestamp() != nil {
		return ctrl.Result{}, nil // owner references let the GC remove children
	}

	var old Status
	if m, ok, _ := unstructured.NestedMap(u.Object, "status"); ok {
		_ = runtime.DefaultUnstructuredConverter.FromUnstructured(m, &old)
	}
	st := old
	st.Conditions = append([]metav1.Condition(nil), old.Conditions...)
	if old.ObservedGeneration != u.GetGeneration() {
		// A new desired state: the deploy clock starts now.
		now := metav1.Now()
		st.RolloutStartedAt, st.LiveAt, st.RolloutSeconds = &now, nil, ""
	}
	st.ObservedGeneration = u.GetGeneration()
	st.GitSHA = u.GetAnnotations()[GitSHAKey]

	var ns corev1.Namespace
	if err := r.Get(ctx, types.NamespacedName{Name: req.Namespace}, &ns); err != nil {
		return ctrl.Result{}, err
	}
	app := &App{Name: u.GetName(), Namespace: u.GetNamespace(), Tenant: ns.Labels[TenantLabel], UID: string(u.GetUID())}
	specMap, _, _ := unstructured.NestedMap(u.Object, "spec")
	if err := runtime.DefaultUnstructuredConverter.FromUnstructured(specMap, &app.Spec); err != nil {
		return r.finish(ctx, u, old, st, ReasonInvalid, err.Error())
	}
	if err := app.normalize(r.Domain); err != nil {
		return r.finish(ctx, u, old, st, ReasonInvalid, err.Error())
	}
	st.Image = app.Spec.Image
	st.URL = ""
	if app.Spec.Access == AccessPublic {
		st.URL = "https://" + app.Spec.Host
	}

	rendered, err := Render(app, r.StorageClass)
	if err != nil {
		return r.finish(ctx, u, old, st, ReasonInvalid, err.Error())
	}
	objs, err := rendered.Objects()
	if err != nil {
		return ctrl.Result{}, err
	}
	for _, o := range objs {
		//nolint:staticcheck // unstructured server-side apply
		if err := r.Patch(ctx, o, client.Apply, client.FieldOwner(FieldOwner), client.ForceOwnership); err != nil {
			if apierrors.IsInvalid(err) || apierrors.IsForbidden(err) || apierrors.IsBadRequest(err) {
				// Admission said no (a host that isn't theirs, quota, ...):
				// retrying won't help until the spec changes, which re-queues.
				return r.finish(ctx, u, old, st, ReasonInvalid,
					fmt.Sprintf("%s %s: %s", o.GetObjectKind().GroupVersionKind().Kind, o.GetName(), apiMessage(err)))
			}
			return ctrl.Result{}, err
		}
	}
	if rendered.Ingress == nil {
		if err := r.deleteOwnedIngress(ctx, app); err != nil {
			return ctrl.Result{}, err
		}
	}

	var d appsv1.Deployment
	if err := r.Get(ctx, types.NamespacedName{Namespace: app.Namespace, Name: app.Name}, &d); err != nil {
		return ctrl.Result{}, err
	}
	st.ReadyReplicas = d.Status.ReadyReplicas
	reason, msg, err := r.rollout(ctx, app, &d)
	if err != nil {
		return ctrl.Result{}, err
	}
	key := types.NamespacedName{Namespace: app.Namespace, Name: app.Name}
	if !r.settledFor(key, u.GetGeneration(), reason == ReasonLive) && reason == ReasonLive {
		reason, msg = ReasonRouting, "waiting for the router to drop the old version"
	}
	if reason == ReasonLive {
		if ok, why := r.live(ctx, app); !ok {
			reason, msg = ReasonRouting, why
		}
	}
	return r.finish(ctx, u, old, st, reason, msg)
}

// rollout reads the Deployment and the newest ReplicaSet's pods.
func (r *Reconciler) rollout(ctx context.Context, app *App, d *appsv1.Deployment) (reason, msg string, err error) {
	want := *app.Spec.Replicas
	if want == 0 {
		return ReasonPaused, "replicas: 0", nil
	}
	if d.Status.ObservedGeneration < d.Generation {
		return ReasonRollingOut, "waiting for the deployment controller", nil
	}
	for _, c := range d.Status.Conditions {
		if c.Type == appsv1.DeploymentProgressing && c.Status == corev1.ConditionFalse && c.Reason == "ProgressDeadlineExceeded" {
			return ReasonFailed, "no progress for 5 minutes: " + c.Message, nil
		}
	}

	rs, err := r.newestReplicaSet(ctx, app, d)
	if err != nil || rs == nil {
		return ReasonRollingOut, "waiting for the new replica set", err
	}
	for _, c := range rs.Status.Conditions {
		if c.Type == appsv1.ReplicaSetReplicaFailure && c.Status == corev1.ConditionTrue {
			return ReasonFailed, "pods can't be created: " + c.Message, nil // e.g. exceeded quota
		}
	}
	var pods corev1.PodList
	if err := r.List(ctx, &pods, client.InNamespace(app.Namespace), client.MatchingLabels{
		AppLabel: app.Name, "pod-template-hash": rs.Labels["pod-template-hash"],
	}); err != nil {
		return "", "", err
	}
	for i := range pods.Items {
		if why := podFailure(&pods.Items[i], app); why != "" {
			return ReasonFailed, why, nil
		}
	}

	s := d.Status
	if s.UpdatedReplicas == want && s.AvailableReplicas == want && s.Replicas == want {
		// The Deployment stops counting a pod the moment it starts
		// terminating, but it keeps serving through its preStop sleep: until
		// it is gone, visitors may still get the old version.
		var all corev1.PodList
		if err := r.List(ctx, &all, client.InNamespace(app.Namespace), client.MatchingLabels{AppLabel: app.Name}); err != nil {
			return "", "", err
		}
		old := 0
		for i := range all.Items {
			if all.Items[i].Labels["pod-template-hash"] != rs.Labels["pod-template-hash"] {
				old++
			}
		}
		if old > 0 {
			return ReasonRollingOut, fmt.Sprintf("%d/%d new pods ready, waiting for %d old to stop", want, want, old), nil
		}
		return ReasonLive, "", nil
	}
	return ReasonRollingOut, fmt.Sprintf("%d/%d new pods ready", min(s.UpdatedReplicas, s.AvailableReplicas), want), nil
}

func (r *Reconciler) newestReplicaSet(ctx context.Context, app *App, d *appsv1.Deployment) (*appsv1.ReplicaSet, error) {
	rev := d.Annotations["deployment.kubernetes.io/revision"]
	var list appsv1.ReplicaSetList
	if err := r.List(ctx, &list, client.InNamespace(app.Namespace), client.MatchingLabels{AppLabel: app.Name}); err != nil {
		return nil, err
	}
	for i := range list.Items {
		rs := &list.Items[i]
		if metav1.IsControlledBy(rs, d) && rs.Annotations["deployment.kubernetes.io/revision"] == rev {
			return rs, nil
		}
	}
	return nil, nil
}

// podFailure says why a new pod will not become ready on its own, or "".
func podFailure(p *corev1.Pod, app *App) string {
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodScheduled && c.Status == corev1.ConditionFalse && c.Reason == corev1.PodReasonUnschedulable {
			return "can't be scheduled: " + c.Message
		}
	}
	stuck := map[string]bool{
		"CrashLoopBackOff": true, "ErrImagePull": true, "ImagePullBackOff": true, "InvalidImageName": true,
		"ErrImageNeverPull": true, "CreateContainerConfigError": true, "CreateContainerError": true,
		"RunContainerError": true,
	}
	for _, cs := range append(p.Status.InitContainerStatuses, p.Status.ContainerStatuses...) {
		if t := cs.LastTerminationState.Terminated; t != nil && t.Reason == "OOMKilled" {
			return fmt.Sprintf("container %s was killed for running out of memory (limit %s)", cs.Name, app.Spec.Resources.Memory)
		}
		w := cs.State.Waiting
		if w == nil || !stuck[w.Reason] {
			continue
		}
		msg := fmt.Sprintf("container %s: %s", cs.Name, w.Reason)
		if t := cs.LastTerminationState.Terminated; t != nil {
			msg += fmt.Sprintf(" (last exit code %d", t.ExitCode)
			if t.Reason != "" && t.Reason != "Error" {
				msg += ", " + t.Reason
			}
			msg += ")"
		}
		if w.Message != "" {
			msg += ": " + w.Message
		}
		return msg
	}
	return ""
}

// live checks the app answers 2xx/3xx at its health path. Public apps are
// checked through Traefik with their Host header -- the exact path nginx
// takes, and Traefik's own 404 for a route it has not loaded yet does not
// count. Private apps are checked at their Service.
func (r *Reconciler) live(ctx context.Context, app *App) (bool, string) {
	var url, host string
	if app.Spec.Access == AccessPublic {
		url, host = "http://"+r.IngressAddr+app.Spec.HealthPath, app.Spec.Host
	} else {
		var svc corev1.Service
		if err := r.Get(ctx, types.NamespacedName{Namespace: app.Namespace, Name: app.Name}, &svc); err != nil {
			return false, err.Error()
		}
		if app.Spec.HealthCheck == HealthTCP {
			// Through the Service, like the app's neighbours will connect.
			addr := net.JoinHostPort(svc.Spec.ClusterIP, "80")
			c, err := (&net.Dialer{Timeout: 2 * time.Second}).DialContext(ctx, "tcp", addr)
			if err != nil {
				return false, "connecting to port 80: " + err.Error()
			}
			c.Close()
			return true, ""
		}
		url = "http://" + svc.Spec.ClusterIP + app.Spec.HealthPath
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return false, err.Error()
	}
	if host != "" {
		req.Host = host
	}
	resp, err := r.HTTP.Do(req)
	if err != nil {
		return false, "GET " + app.Spec.HealthPath + ": " + err.Error()
	}
	resp.Body.Close()
	if resp.StatusCode >= 200 && resp.StatusCode < 400 {
		return true, ""
	}
	// A sign-in-required app: the gateway refused the (anonymous) check,
	// which it only does for a route Traefik has loaded. The pods' own
	// readiness probe has already checked the health path.
	if app.Spec.Auth.Mode == AuthRequired && resp.Header.Get("X-Fam-Gateway") != "" &&
		(resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden) {
		return true, ""
	}
	return false, fmt.Sprintf("GET %s answered %d", app.Spec.HealthPath, resp.StatusCode)
}

func (r *Reconciler) deleteOwnedIngress(ctx context.Context, app *App) error {
	var ing networkingv1.Ingress
	err := r.Get(ctx, types.NamespacedName{Namespace: app.Namespace, Name: app.Name}, &ing)
	if apierrors.IsNotFound(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if ing.Labels[ManagedByKey] != ManagedByName {
		return nil
	}
	return client.IgnoreNotFound(r.Delete(ctx, &ing))
}

// finish records the outcome on the Ready condition and decides when to look
// again. While a rollout is moving it polls every half second: the watches
// would get there too, but the live check has no event to wake it.
func (r *Reconciler) finish(ctx context.Context, u *unstructured.Unstructured, old, st Status, reason, msg string) (ctrl.Result, error) {
	ready := reason == ReasonLive || reason == ReasonPaused
	cond := metav1.Condition{
		Type: "Ready", Status: metav1.ConditionFalse, Reason: reason, Message: msg,
		ObservedGeneration: st.ObservedGeneration,
	}
	if ready {
		cond.Status = metav1.ConditionTrue
		if cond.Message == "" {
			cond.Message = "serving " + st.URL
		}
		if st.LiveAt == nil {
			now := metav1.Now()
			st.LiveAt = &now
			if st.RolloutStartedAt != nil {
				secs := now.Sub(st.RolloutStartedAt.Time).Seconds()
				st.RolloutSeconds = fmt.Sprintf("%.1f", secs)
				if r.Metrics != nil && reason == ReasonLive {
					r.Metrics.RolloutSeconds.WithLabelValues(u.GetNamespace()).Observe(secs)
				}
			}
		}
	}
	meta.SetStatusCondition(&st.Conditions, cond)

	if !equality.Semantic.DeepEqual(old, st) {
		m, err := runtime.DefaultUnstructuredConverter.ToUnstructured(&st)
		if err != nil {
			return ctrl.Result{}, err
		}
		u.Object["status"] = m
		if err := r.Status().Update(ctx, u); err != nil {
			if apierrors.IsConflict(err) {
				return ctrl.Result{Requeue: true}, nil
			}
			return ctrl.Result{}, err
		}
		if old.conditionReason() != reason {
			log.FromContext(ctx).Info("state", "reason", reason, "message", msg, "generation", st.ObservedGeneration)
		}
	}

	switch reason {
	case ReasonRollingOut, ReasonRouting:
		return ctrl.Result{RequeueAfter: 500 * time.Millisecond}, nil
	case ReasonFailed:
		return ctrl.Result{RequeueAfter: 10 * time.Second}, nil
	}
	return ctrl.Result{}, nil
}

func (s Status) conditionReason() string {
	if c := meta.FindStatusCondition(s.Conditions, "Ready"); c != nil {
		return c.Reason
	}
	return ""
}

// apiMessage trims the boilerplate around an admission denial.
func apiMessage(err error) string {
	msg := err.Error()
	if i := strings.Index(msg, "denied request: "); i >= 0 {
		return msg[i+len("denied request: "):]
	}
	return msg
}

// SetupWithManager registers the controller: FamilyApps, plus the children
// whose status moves a rollout along.
func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	fa := &unstructured.Unstructured{}
	fa.SetGroupVersionKind(GVK)
	byAppLabel := handler.EnqueueRequestsFromMapFunc(func(_ context.Context, o client.Object) []reconcile.Request {
		name := o.GetLabels()[AppLabel]
		if name == "" || o.GetLabels()[ManagedByKey] != ManagedByName {
			return nil
		}
		return []reconcile.Request{{NamespacedName: types.NamespacedName{Namespace: o.GetNamespace(), Name: name}}}
	})
	return ctrl.NewControllerManagedBy(mgr).
		Named("familyapp").
		For(fa).
		Owns(&appsv1.Deployment{}).
		Watches(&corev1.Pod{}, byAppLabel).
		Watches(&appsv1.ReplicaSet{}, byAppLabel).
		Complete(r)
}
