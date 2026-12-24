package controller

import (
	"fmt"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/intstr"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// Rendered is everything one FamilyApp turns into.
type Rendered struct {
	Deployment *appsv1.Deployment
	Service    *corev1.Service
	Ingress    *networkingv1.Ingress // nil when access is private
	Volumes    []*corev1.PersistentVolumeClaim
}

func (a *App) labels() map[string]string {
	return map[string]string{
		AppLabel:                 a.Name,
		"app.kubernetes.io/name": a.Name,
		ManagedByKey:             ManagedByName,
	}
}

func (a *App) selector() map[string]string {
	return map[string]string{AppLabel: a.Name}
}

func (a *App) ownerRef() metav1.OwnerReference {
	yes := true
	return metav1.OwnerReference{
		APIVersion:         Group + "/" + Version,
		Kind:               Kind,
		Name:               a.Name,
		UID:                types.UID(a.UID),
		Controller:         &yes,
		BlockOwnerDeletion: &yes,
	}
}

func (a *App) meta(name string, owned bool) metav1.ObjectMeta {
	m := metav1.ObjectMeta{Name: name, Namespace: a.Namespace, Labels: a.labels()}
	if owned {
		m.OwnerReferences = []metav1.OwnerReference{a.ownerRef()}
	}
	return m
}

func volumeClaimName(app, vol string) string { return app + "-" + vol }

// Render builds the child objects. storageClass names the class for volumes.
func Render(a *App, storageClass string) (*Rendered, error) {
	s := a.Spec
	memory, err := resource.ParseQuantity(s.Resources.Memory)
	if err != nil {
		return nil, fmt.Errorf("spec.resources.memory: %w", err)
	}
	cpu, err := resource.ParseQuantity(s.Resources.CPU)
	if err != nil {
		return nil, fmt.Errorf("spec.resources.cpu: %w", err)
	}

	r := &Rendered{}
	var mounts []corev1.VolumeMount
	var podVolumes []corev1.Volume
	for _, v := range s.Volumes {
		size, err := resource.ParseQuantity(v.Size)
		if err != nil {
			return nil, fmt.Errorf("volume %s size: %w", v.Name, err)
		}
		claim := volumeClaimName(a.Name, v.Name)
		// Not owned: deleting the app must not delete its data. Removing a
		// volume from the spec leaves the claim too; the tenant (or we)
		// delete it on purpose.
		r.Volumes = append(r.Volumes, &corev1.PersistentVolumeClaim{
			TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "PersistentVolumeClaim"},
			ObjectMeta: a.meta(claim, false),
			Spec: corev1.PersistentVolumeClaimSpec{
				AccessModes:      []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce},
				StorageClassName: &storageClass,
				Resources: corev1.VolumeResourceRequirements{
					Requests: corev1.ResourceList{corev1.ResourceStorage: size},
				},
			},
		})
		podVolumes = append(podVolumes, corev1.Volume{
			Name: v.Name,
			VolumeSource: corev1.VolumeSource{
				PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: claim},
			},
		})
		mounts = append(mounts, corev1.VolumeMount{Name: v.Name, MountPath: v.Path})
	}

	env := make([]corev1.EnvVar, 0, len(s.Env)+1)
	for _, e := range sortedEnv(s.Env) {
		env = append(env, corev1.EnvVar{Name: e.Name, Value: e.Value})
	}
	env = append(env, corev1.EnvVar{Name: "PORT", Value: fmt.Sprint(s.Port)})

	probe := func(period, failures int32) *corev1.Probe {
		handler := corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{
			Path: s.HealthPath,
			Port: intstr.FromInt32(s.Port),
		}}
		if s.HealthCheck == HealthTCP {
			handler = corev1.ProbeHandler{TCPSocket: &corev1.TCPSocketAction{Port: intstr.FromInt32(s.Port)}}
		}
		return &corev1.Probe{
			ProbeHandler:     handler,
			PeriodSeconds:    period,
			FailureThreshold: failures,
			TimeoutSeconds:   2,
		}
	}

	no := false
	// preStop keeps an old pod answering for a few seconds after it leaves
	// the endpoints: Traefik needs up to its throttle interval to stop
	// sending it traffic, and without this a rollout shows visitors 502s.
	grace := int64(15)
	strategy := appsv1.DeploymentStrategy{
		// Start the new pod before stopping the old one: the deploy is done
		// the moment the new one is ready.
		Type: appsv1.RollingUpdateDeploymentStrategyType,
		RollingUpdate: &appsv1.RollingUpdateDeployment{
			MaxSurge:       ptr(intstr.FromInt32(1)),
			MaxUnavailable: ptr(intstr.FromInt32(0)),
		},
	}
	if len(s.Volumes) > 0 {
		// Two copies of an app on one volume (often SQLite) is how data gets
		// corrupted. Recreate means a short gap instead.
		strategy = appsv1.DeploymentStrategy{Type: appsv1.RecreateDeploymentStrategyType}
	}

	r.Deployment = &appsv1.Deployment{
		TypeMeta:   metav1.TypeMeta{APIVersion: "apps/v1", Kind: "Deployment"},
		ObjectMeta: a.meta(a.Name, true),
		Spec: appsv1.DeploymentSpec{
			Replicas:                s.Replicas,
			Selector:                &metav1.LabelSelector{MatchLabels: a.selector()},
			Strategy:                strategy,
			RevisionHistoryLimit:    ptr(int32(3)),
			ProgressDeadlineSeconds: ptr(int32(300)),
			Template: corev1.PodTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{Labels: a.labels()},
				Spec: corev1.PodSpec{
					RuntimeClassName:              ptr(RuntimeClass),
					AutomountServiceAccountToken:  &no,
					EnableServiceLinks:            &no,
					TerminationGracePeriodSeconds: &grace,
					Volumes:                       podVolumes,
					Containers: []corev1.Container{{
						Name:    "app",
						Image:   s.Image,
						Command: s.Command,
						Args:    s.Args,
						Env:     env,
						Ports: []corev1.ContainerPort{{
							Name: "http", ContainerPort: s.Port, Protocol: corev1.ProtocolTCP,
						}},
						// Probe every second from the start: a 10s default
						// period alone would eat a third of the deploy budget.
						Lifecycle: &corev1.Lifecycle{PreStop: &corev1.LifecycleHandler{
							Sleep: &corev1.SleepAction{Seconds: 5},
						}},
						StartupProbe:   probe(1, 120),
						ReadinessProbe: probe(1, 3),
						LivenessProbe:  probe(10, 6),
						Resources: corev1.ResourceRequirements{
							Limits: corev1.ResourceList{
								corev1.ResourceMemory: memory,
								corev1.ResourceCPU:    cpu,
							},
							Requests: corev1.ResourceList{
								corev1.ResourceMemory: memory,
								corev1.ResourceCPU:    resource.MustParse("10m"),
							},
						},
						VolumeMounts: mounts,
						SecurityContext: &corev1.SecurityContext{
							AllowPrivilegeEscalation: &no,
							SeccompProfile:           &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault},
						},
					}},
				},
			},
		},
	}

	// Port 80 for http://<app>; the app's own port too, so a database is
	// reached where its clients expect it (db:5432).
	ports := []corev1.ServicePort{{
		Name: "http", Port: 80, TargetPort: intstr.FromString("http"), Protocol: corev1.ProtocolTCP,
	}}
	if s.Port != 80 {
		ports = append(ports, corev1.ServicePort{
			Name: "app", Port: s.Port, TargetPort: intstr.FromString("http"), Protocol: corev1.ProtocolTCP,
		})
	}
	r.Service = &corev1.Service{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Service"},
		ObjectMeta: a.meta(a.Name, true),
		Spec: corev1.ServiceSpec{
			Type:     corev1.ServiceTypeClusterIP,
			Selector: a.selector(),
			Ports:    ports,
		},
	}

	if s.Access == AccessPublic {
		prefix := networkingv1.PathTypePrefix
		r.Ingress = &networkingv1.Ingress{
			TypeMeta:   metav1.TypeMeta{APIVersion: "networking.k8s.io/v1", Kind: "Ingress"},
			ObjectMeta: a.meta(a.Name, true),
			Spec: networkingv1.IngressSpec{
				IngressClassName: ptr(IngressClass),
				Rules: []networkingv1.IngressRule{{
					Host: s.Host,
					IngressRuleValue: networkingv1.IngressRuleValue{HTTP: &networkingv1.HTTPIngressRuleValue{
						Paths: []networkingv1.HTTPIngressPath{{
							Path:     "/",
							PathType: &prefix,
							Backend: networkingv1.IngressBackend{Service: &networkingv1.IngressServiceBackend{
								Name: a.Name,
								Port: networkingv1.ServiceBackendPort{Name: "http"},
							}},
						}},
					}},
				}},
			},
		}
	}
	return r, nil
}

// Objects returns the rendered children in apply order, as unstructured
// objects for server-side apply.
func (r *Rendered) Objects() ([]client.Object, error) {
	var typed []runtime.Object
	for _, v := range r.Volumes {
		typed = append(typed, v)
	}
	typed = append(typed, r.Deployment, r.Service)
	if r.Ingress != nil {
		typed = append(typed, r.Ingress)
	}
	out := make([]client.Object, 0, len(typed))
	for _, t := range typed {
		m, err := runtime.DefaultUnstructuredConverter.ToUnstructured(t)
		if err != nil {
			return nil, err
		}
		u := &unstructured.Unstructured{Object: m}
		// Server-side apply must not see fields we never set as "set to
		// empty"; ToUnstructured leaves these behind.
		unstructured.RemoveNestedField(u.Object, "metadata", "creationTimestamp")
		unstructured.RemoveNestedField(u.Object, "spec", "template", "metadata", "creationTimestamp")
		unstructured.RemoveNestedField(u.Object, "status")
		out = append(out, u)
	}
	return out, nil
}

func ptr[T any](v T) *T { return &v }
