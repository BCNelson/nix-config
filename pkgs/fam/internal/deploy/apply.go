package deploy

import (
	"context"
	"fmt"
	"strconv"
	"sync"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/rest"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"fam/internal/controller"
)

const (
	runNumberKey = "fam.nel.family/run-number"
	repoKey      = "fam.nel.family/repository"
	ciUser       = "fam-ci"
	fieldOwner   = "famd"
)

// Applier writes FamilyApps as the tenant's deploy identity: famd's own
// service account may only impersonate fam-ci in the tenant-<name>-deploy
// groups, so namespace RBAC -- not famd -- decides what a tenant can touch.
type Applier struct {
	Base *rest.Config

	mu      sync.Mutex
	clients map[string]client.Client
}

func (a *Applier) client(tenant string) (client.Client, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if c, ok := a.clients[tenant]; ok {
		return c, nil
	}
	cfg := rest.CopyConfig(a.Base)
	cfg.Impersonate = rest.ImpersonationConfig{UserName: ciUser, Groups: []string{"tenant-" + tenant + "-deploy"}}
	c, err := client.New(cfg, client.Options{})
	if err != nil {
		return nil, err
	}
	if a.clients == nil {
		a.clients = map[string]client.Client{}
	}
	a.clients[tenant] = c
	return c, nil
}

// Apply writes the FamilyApp for af with the given image and returns the
// generation the controller will report against.
func (a *Applier) Apply(ctx context.Context, tenant string, af *AppFile, image string, claims *CIClaims) (int64, error) {
	c, err := a.client(tenant)
	if err != nil {
		return 0, err
	}
	ns := "t-" + tenant

	cur := &unstructured.Unstructured{}
	cur.SetGroupVersionKind(controller.GVK)
	if err := c.Get(ctx, types.NamespacedName{Namespace: ns, Name: af.Name}, cur); err == nil {
		if err := mayReplace(cur.GetAnnotations(), af, claims); err != nil {
			return 0, err
		}
	} else if !apierrors.IsNotFound(err) {
		return 0, err
	}

	spec := runtime.DeepCopyJSON(af.Spec)
	spec["image"] = image
	u := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": controller.Group + "/" + controller.Version,
		"kind":       controller.Kind,
		"metadata": map[string]any{
			"name":      af.Name,
			"namespace": ns,
			"annotations": map[string]any{
				controller.GitSHAKey: claims.SHA,
				runNumberKey:         strconv.FormatInt(claims.Run(), 10),
				repoKey:              claims.Repository,
			},
		},
		"spec": spec,
	}}
	//nolint:staticcheck // unstructured server-side apply
	if err := c.Patch(ctx, u, client.Apply, client.FieldOwner(fieldOwner), client.ForceOwnership); err != nil {
		return 0, fmt.Errorf("%s: %s", af.File, apiError(err))
	}
	return u.GetGeneration(), nil
}

// Wait follows the FamilyApp's Ready condition for generation gen until it
// is final. It reports each change of reason.
func (a *Applier) Wait(ctx context.Context, tenant, app string, gen int64, emit func(Event)) (url string, err error) {
	c, err := a.client(tenant)
	if err != nil {
		return "", err
	}
	last := ""
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for {
		u := &unstructured.Unstructured{}
		u.SetGroupVersionKind(controller.GVK)
		if err := c.Get(ctx, types.NamespacedName{Namespace: "t-" + tenant, Name: app}, u); err != nil {
			return "", err
		}
		var st controller.Status
		if m, ok, _ := unstructured.NestedMap(u.Object, "status"); ok {
			_ = runtime.DefaultUnstructuredConverter.FromUnstructured(m, &st)
		}
		if cond := meta.FindStatusCondition(st.Conditions, "Ready"); cond != nil && cond.ObservedGeneration == gen {
			if now := cond.Reason + ": " + cond.Message; now != last {
				last = now
				emit(Event{Stage: "rollout", App: app, Message: cond.Reason, Detail: cond.Message})
			}
			switch cond.Reason {
			case controller.ReasonLive, controller.ReasonPaused:
				if cond.Status == metav1.ConditionTrue {
					return st.URL, nil
				}
			case controller.ReasonFailed, controller.ReasonInvalid:
				return "", fmt.Errorf("%s: %s", cond.Reason, cond.Message)
			}
		}
		select {
		case <-ctx.Done():
			return "", fmt.Errorf("gave up waiting for %s to go live: %w", app, ctx.Err())
		case <-tick.C:
		}
	}
}

func apiError(err error) string {
	if s, ok := err.(apierrors.APIStatus); ok {
		return s.Status().Message
	}
	return err.Error()
}

// mayReplace decides whether a deploy may overwrite the app that is there
// now (its annotations given).
//
// An app belongs to the repository that first deployed it: app names are
// per tenant, so a second repository using the same name would otherwise
// replace the first one's app, and each push of either would flip it back.
//
// Forward only: a slow run for an older commit must not replace a newer one
// that already deployed. Run numbers count per repository, so they compare
// only within one.
func mayReplace(cur map[string]string, af *AppFile, claims *CIClaims) error {
	if owner := cur[repoKey]; owner != "" && owner != claims.Repository {
		return fmt.Errorf("%s: app %q is already deployed from %s: give this one another name (`name:` in the app file)", af.File, af.Name, owner)
	}
	if run := claims.Run(); run >= 0 {
		if prev, err := strconv.ParseInt(cur[runNumberKey], 10, 64); err == nil && prev > run {
			return fmt.Errorf("superseded: run %d already deployed %s", prev, af.Name)
		}
	}
	return nil
}
