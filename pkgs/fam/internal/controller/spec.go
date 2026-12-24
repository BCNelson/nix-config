// Package controller reconciles FamilyApp objects (fam.nel.family/v1alpha1)
// into the Kubernetes objects that run them: a Deployment under gVisor, a
// Service, an Ingress and any volumes.
//
// FamilyApp is read as unstructured data and converted into the plain Go
// structs below, so there is no generated client code. The CRD's OpenAPI
// schema (modules/nixos/familyCluster/crd.nix) is the source of truth for
// validation; normalize() only fills defaults.
package controller

import (
	"fmt"
	"sort"
	"strings"
)

const (
	Group   = "fam.nel.family"
	Version = "v1alpha1"
	Kind    = "FamilyApp"

	// Labels and annotations.
	TenantLabel   = "fam.nel.family/tenant"
	AppLabel      = "fam.nel.family/app"
	GitSHAKey     = "fam.nel.family/git-sha"
	ManagedByKey  = "app.kubernetes.io/managed-by"
	ManagedByName = "fam"
	FieldOwner    = "fam-controller"

	RuntimeClass = "gvisor"
	IngressClass = "fam"

	// PlatformRegistry is the cluster's own registry, where famd pushes
	// what it builds: <tenant>/<app>.
	PlatformRegistry = "registry.fam.internal"
)

// Spec mirrors the CRD's spec.
type Spec struct {
	Image      string `json:"image"`
	Port       int32  `json:"port,omitempty"`
	Host       string `json:"host,omitempty"`
	Access     string `json:"access,omitempty"`
	Replicas   *int32 `json:"replicas,omitempty"`
	HealthPath string `json:"healthPath,omitempty"`
	// HealthCheck is HealthHTTP (default) or HealthTCP.
	HealthCheck string            `json:"healthCheck,omitempty"`
	Command     []string          `json:"command,omitempty"`
	Args        []string          `json:"args,omitempty"`
	Env         map[string]string `json:"env,omitempty"`
	Resources   Resources         `json:"resources,omitempty"`
	Volumes     []Volume          `json:"volumes,omitempty"`
	Auth        Auth              `json:"auth,omitempty"`
}

// Auth is how visitors sign in; famd enforces it in front of the app.
type Auth struct {
	Mode        string   `json:"mode,omitempty"`
	Groups      []string `json:"groups,omitempty"`
	PublicPaths []string `json:"publicPaths,omitempty"`
}

const (
	AuthPublic   = "public"
	AuthOptional = "optional"
	AuthRequired = "required"
)

type Resources struct {
	CPU    string `json:"cpu,omitempty"`
	Memory string `json:"memory,omitempty"`
}

type Volume struct {
	Name string `json:"name"`
	Path string `json:"path"`
	Size string `json:"size"`
}

// App is one FamilyApp, with defaults filled in and the facts the renderer
// needs about where it lives.
type App struct {
	Name      string
	Namespace string
	Tenant    string
	UID       string
	Spec      Spec
}

const (
	HealthHTTP = "http"
	HealthTCP  = "tcp"

	AccessPublic  = "public"
	AccessPrivate = "private"
)

// Normalize fills defaults, as the controller does; famd uses it to see an
// app the way the controller renders it.
func (a *App) Normalize(domain string) error { return a.normalize(domain) }

// normalize fills defaults. domain is the cluster's apps domain.
func (a *App) normalize(domain string) error {
	s := &a.Spec
	if s.Image == "" {
		return fmt.Errorf("spec.image is required")
	}
	if rest, ok := strings.CutPrefix(s.Image, PlatformRegistry+"/"); ok {
		// Another tenant's image could carry their code and whatever they
		// baked into it.
		if owner, _, _ := strings.Cut(rest, "/"); owner != a.Tenant || a.Tenant == "" {
			return fmt.Errorf("spec.image: %s/%s/... belongs to another tenant", PlatformRegistry, owner)
		}
	}
	if s.Port == 0 {
		s.Port = 8080
	}
	if s.Access == "" {
		s.Access = AccessPublic
	}
	if s.Access != AccessPublic && s.Access != AccessPrivate {
		return fmt.Errorf("spec.access %q is not supported (public or private)", s.Access)
	}
	if s.Auth.Mode == "" {
		s.Auth.Mode = AuthPublic
	}
	switch s.Auth.Mode {
	case AuthPublic, AuthOptional, AuthRequired:
	default:
		return fmt.Errorf("spec.auth.mode %q is not supported (public, optional or required)", s.Auth.Mode)
	}
	if s.Auth.Mode != AuthRequired && (len(s.Auth.Groups) > 0 || len(s.Auth.PublicPaths) > 0) {
		return fmt.Errorf("spec.auth.groups and publicPaths only apply with mode: required")
	}
	if s.Replicas == nil {
		one := int32(1)
		s.Replicas = &one
	}
	if s.HealthCheck == "" {
		s.HealthCheck = HealthHTTP
	}
	switch s.HealthCheck {
	case HealthHTTP:
		if s.HealthPath == "" {
			s.HealthPath = "/"
		}
	case HealthTCP:
		// Public apps are reached over HTTP, so their health is an HTTP
		// question (the CRD says the same; this covers older objects).
		if s.Access != AccessPrivate || s.HealthPath != "" {
			return fmt.Errorf("spec.healthCheck: tcp is for access: private apps, without a healthPath")
		}
	default:
		return fmt.Errorf("spec.healthCheck %q is not supported (http or tcp)", s.HealthCheck)
	}
	if s.Resources.Memory == "" {
		s.Resources.Memory = "256Mi"
	}
	if s.Resources.CPU == "" {
		s.Resources.CPU = "500m"
	}
	if s.Host == "" && s.Access == AccessPublic {
		if a.Tenant == "" {
			return fmt.Errorf("namespace %s is not a tenant namespace (no %s label)", a.Namespace, TenantLabel)
		}
		s.Host = fmt.Sprintf("%s-%s.%s", a.Name, a.Tenant, domain)
	}
	if len(s.Volumes) > 0 && *s.Replicas > 1 {
		return fmt.Errorf("an app with volumes runs at most one copy (replicas: 0 or 1)")
	}
	seen := map[string]bool{}
	for _, v := range s.Volumes {
		if seen[v.Name] {
			return fmt.Errorf("volume %q is listed twice", v.Name)
		}
		seen[v.Name] = true
	}
	return nil
}

// sortedEnv returns env as a stable list, so an unchanged spec renders an
// unchanged pod template (map order would otherwise roll pods for nothing).
func sortedEnv(env map[string]string) []envVar {
	keys := make([]string, 0, len(env))
	for k := range env {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]envVar, 0, len(keys))
	for _, k := range keys {
		out = append(out, envVar{Name: k, Value: env[k]})
	}
	return out
}

type envVar struct{ Name, Value string }
