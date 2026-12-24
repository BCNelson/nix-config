package gateway

import (
	"context"
	"log/slog"
	"strings"
	"sync"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/dynamic/dynamicinformer"
	"k8s.io/client-go/tools/cache"

	"fam/internal/controller"
)

// Apps keeps every public FamilyApp by host, as the controller renders it.
type Apps struct {
	Domain string
	Log    *slog.Logger

	mu     sync.RWMutex
	byHost map[string]*controller.App
	synced func() bool
}

var familyApps = schema.GroupVersionResource{Group: controller.Group, Version: controller.Version, Resource: "familyapps"}

// Watch starts an informer on FamilyApps in every namespace.
func (a *Apps) Watch(ctx context.Context, dyn dynamic.Interface) {
	f := dynamicinformer.NewDynamicSharedInformerFactory(dyn, 0)
	inf := f.ForResource(familyApps).Informer()
	rebuild := func(any) { a.rebuild(inf.GetStore()) }
	_, _ = inf.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: rebuild, UpdateFunc: func(_, n any) { rebuild(n) }, DeleteFunc: rebuild,
	})
	a.synced = inf.HasSynced
	f.Start(ctx.Done())
}

func (a *Apps) Synced() bool { return a.synced != nil && a.synced() }

func (a *Apps) rebuild(store cache.Store) {
	m := map[string]*controller.App{}
	for _, o := range store.List() {
		u, ok := o.(*unstructured.Unstructured)
		if !ok {
			continue
		}
		tenant, ok := strings.CutPrefix(u.GetNamespace(), "t-")
		if !ok {
			continue
		}
		app := &controller.App{Name: u.GetName(), Namespace: u.GetNamespace(), Tenant: tenant, UID: string(u.GetUID())}
		spec, _, _ := unstructured.NestedMap(u.Object, "spec")
		if err := runtime.DefaultUnstructuredConverter.FromUnstructured(spec, &app.Spec); err != nil {
			continue
		}
		if err := app.Normalize(a.Domain); err != nil || app.Spec.Access != controller.AccessPublic {
			continue
		}
		// First claim wins, as admission makes hosts unique per tenant; a
		// clash across tenants is impossible (hosts are tenant-scoped).
		if _, dup := m[app.Spec.Host]; !dup {
			m[app.Spec.Host] = app
		}
	}
	a.mu.Lock()
	a.byHost = m
	a.mu.Unlock()
}

func (a *Apps) Lookup(host string) *controller.App {
	host = strings.ToLower(strings.TrimSuffix(host, "."))
	if i := strings.LastIndexByte(host, ':'); i >= 0 && !strings.Contains(host[i:], "]") {
		host = host[:i]
	}
	a.mu.RLock()
	defer a.mu.RUnlock()
	return a.byHost[host]
}

// Set replaces the table (tests).
func (a *Apps) Set(apps ...*controller.App) {
	m := map[string]*controller.App{}
	for _, app := range apps {
		m[app.Spec.Host] = app
	}
	a.mu.Lock()
	a.byHost = m
	a.mu.Unlock()
	a.synced = func() bool { return true }
}
