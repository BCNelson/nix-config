// Package portal is what family members (and their agents) talk to: the
// MCP server at /mcp and the small API the fam CLI uses at /v1/. Both take
// famd's own OAuth access tokens (gateway.OAuth), and every action is
// checked against the tenants the person belongs to.
//
// famd reads with its own service account; it never acts as a tenant's
// deploy identity here. Deploys stay CI's job (git push), so nothing here
// can change what an app runs -- only look at it, restart it, and hand out
// Forgejo credentials.
package portal

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/modelcontextprotocol/go-sdk/oauthex"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"

	"fam/internal/controller"
	"fam/internal/data"
	"fam/internal/docsweb"
	"fam/internal/gateway"
)

// Portal serves /mcp and /v1/.
type Portal struct {
	OAuth   *gateway.OAuth
	Kube    kubernetes.Interface
	Dynamic dynamic.Interface
	// Members maps tenant -> Forgejo/Authentik usernames.
	Members map[string][]string
	// Forgejo, for credentials (Authorized Integrations accept JWTs famd
	// signs: issuer = famd, audience = ForgejoAudience).
	ForgejoURL      string
	ForgejoAudience string
	Domain          string
	Version         string
	// Data reads apps' databases (query_data); nil turns it off.
	Data *data.Access
	Log  *slog.Logger
}

var familyApps = schema.GroupVersionResource{Group: controller.Group, Version: controller.Version, Resource: "familyapps"}

func (p *Portal) Routes(mux *http.ServeMux) {
	base := p.OAuth.SSO.PublicURL
	meta := &oauthex.ProtectedResourceMetadata{
		Resource:               base + "/mcp",
		AuthorizationServers:   []string{base},
		BearerMethodsSupported: []string{"header"},
		ScopesSupported:        []string{"fam"},
		ResourceName:           "Family cluster",
	}
	mux.Handle("GET /.well-known/oauth-protected-resource", auth.ProtectedResourceMetadataHandler(meta))
	mux.Handle("GET /.well-known/oauth-protected-resource/mcp", auth.ProtectedResourceMetadataHandler(meta))
	bearer := auth.RequireBearerToken(p.verify, &auth.RequireBearerTokenOptions{
		ResourceMetadataURL: base + "/.well-known/oauth-protected-resource",
	})
	mux.Handle("/mcp", bearer(p.mcpHandler()))
	mux.Handle("GET /v1/me", bearer(http.HandlerFunc(p.me)))
	mux.Handle("POST /v1/forgejo-token", bearer(http.HandlerFunc(p.forgejoToken)))
	p.apiRoutes(mux, bearer)
	p.dataRoutes(mux, bearer)
	p.docsRoutes(mux)
}

// docsRoutes serves the documentation to family members: browsers signed in
// to famd (its SSO cookie), and the CLI with its access token.
func (p *Portal) docsRoutes(mux *http.ServeMux) {
	sso := p.OAuth.SSO
	(&docsweb.Handler{
		Vars: p.docVars(),
		Allow: func(r *http.Request) bool {
			if sso.Signed(r) != nil {
				return true
			}
			raw, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
			if !ok {
				return false
			}
			_, _, err := p.OAuth.VerifyAccess(raw)
			return err == nil
		},
		Deny: func(w http.ResponseWriter, r *http.Request) {
			if r.Header.Get("Authorization") == "" && strings.Contains(r.Header.Get("Accept"), "text/html") {
				http.Redirect(w, r, sso.LoginURL(sso.PublicURL+r.URL.RequestURI()), http.StatusFound)
				return
			}
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte("Sign in first: fam login\n"))
		},
	}).Routes(mux)
}

func (p *Portal) verify(_ context.Context, raw string, _ *http.Request) (*auth.TokenInfo, error) {
	g, exp, err := p.OAuth.VerifyAccess(raw)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", auth.ErrInvalidToken, err)
	}
	return &auth.TokenInfo{Scopes: []string{"fam"}, Expiration: exp, UserID: g.User, Extra: map[string]any{"grant": g}}, nil
}

func grantOf(ctx context.Context) *gateway.Grant {
	if ti := auth.TokenInfoFromContext(ctx); ti != nil {
		if g, ok := ti.Extra["grant"].(*gateway.Grant); ok {
			return g
		}
	}
	return nil
}

// tenantsOf lists the tenants user belongs to, sorted.
func (p *Portal) tenantsOf(user string) []string {
	var out []string
	for t, ms := range p.Members {
		if slices.Contains(ms, user) {
			out = append(out, t)
		}
	}
	sort.Strings(out)
	return out
}

// tenant resolves the tenant a request means: the one given (which the
// person must belong to), or their only one.
func (p *Portal) tenant(ctx context.Context, asked string) (string, *gateway.Grant, error) {
	g := grantOf(ctx)
	if g == nil {
		return "", nil, fmt.Errorf("not signed in")
	}
	mine := p.tenantsOf(g.User)
	if asked == "" {
		switch len(mine) {
		case 0:
			return "", g, fmt.Errorf("%s isn't a member of any family cluster tenant yet; ask Bradley to add you", g.User)
		case 1:
			return mine[0], g, nil
		default:
			return "", g, fmt.Errorf("you belong to several tenants (%s): say which", strings.Join(mine, ", "))
		}
	}
	if !slices.Contains(mine, asked) {
		return "", g, fmt.Errorf("you aren't a member of tenant %q (yours: %s)", asked, strings.Join(mine, ", "))
	}
	return asked, g, nil
}

// --- what the tools and the API report -------------------------------------

type AppSummary struct {
	Tenant   string `json:"tenant"`
	Name     string `json:"name"`
	URL      string `json:"url,omitempty"`
	Ready    bool   `json:"ready"`
	Reason   string `json:"reason,omitempty"`
	Message  string `json:"message,omitempty"`
	Image    string `json:"image,omitempty"`
	GitSHA   string `json:"gitSha,omitempty"`
	Auth     string `json:"auth,omitempty"`
	Replicas int32  `json:"replicas"`
	LiveAt   string `json:"liveAt,omitempty"`
}

func (p *Portal) apps(ctx context.Context, tenant string) ([]AppSummary, error) {
	list, err := p.Dynamic.Resource(familyApps).Namespace("t-"+tenant).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, err
	}
	out := []AppSummary{}
	for i := range list.Items {
		out = append(out, summarize(tenant, &list.Items[i], p.Domain))
	}
	return out, nil
}

func summarize(tenant string, u *unstructured.Unstructured, domain string) AppSummary {
	app := controller.App{Name: u.GetName(), Namespace: u.GetNamespace(), Tenant: tenant}
	spec, _, _ := unstructured.NestedMap(u.Object, "spec")
	_ = runtime.DefaultUnstructuredConverter.FromUnstructured(spec, &app.Spec)
	_ = app.Normalize(domain)
	var st controller.Status
	if m, ok, _ := unstructured.NestedMap(u.Object, "status"); ok {
		_ = runtime.DefaultUnstructuredConverter.FromUnstructured(m, &st)
	}
	s := AppSummary{Tenant: tenant, Name: u.GetName(), URL: st.URL, Image: app.Spec.Image,
		GitSHA: u.GetAnnotations()[controller.GitSHAKey], Auth: app.Spec.Auth.Mode}
	if app.Spec.Replicas != nil {
		s.Replicas = *app.Spec.Replicas
	}
	for _, c := range st.Conditions {
		if c.Type == "Ready" {
			s.Ready = c.Status == metav1.ConditionTrue
			s.Reason, s.Message = c.Reason, c.Message
		}
	}
	if st.LiveAt != nil {
		s.LiveAt = st.LiveAt.UTC().Format(time.RFC3339)
	}
	return s
}

type PodInfo struct {
	Name      string `json:"name"`
	Phase     string `json:"phase"`
	Ready     bool   `json:"ready"`
	Restarts  int32  `json:"restarts"`
	Started   string `json:"started,omitempty"`
	LastState string `json:"lastState,omitempty"` // why the previous container ended
	Waiting   string `json:"waiting,omitempty"`   // why it isn't running now
}

type Event struct {
	Time    string `json:"time"`
	Type    string `json:"type"`
	Object  string `json:"object"`
	Reason  string `json:"reason"`
	Message string `json:"message"`
}

type AppDetail struct {
	AppSummary
	Pods   []PodInfo `json:"pods"`
	Events []Event   `json:"events"`
}

func (p *Portal) appDetail(ctx context.Context, tenant, name string) (*AppDetail, error) {
	ns := "t-" + tenant
	u, err := p.Dynamic.Resource(familyApps).Namespace(ns).Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		return nil, fmt.Errorf("no app %q in %s: %w", name, tenant, err)
	}
	d := &AppDetail{AppSummary: summarize(tenant, u, p.Domain), Pods: []PodInfo{}, Events: []Event{}}
	pods, err := p.pods(ctx, ns, name)
	if err != nil {
		return nil, err
	}
	objs := map[string]bool{name: true}
	for _, pod := range pods {
		objs[pod.Name] = true
		pi := PodInfo{Name: pod.Name, Phase: string(pod.Status.Phase)}
		if pod.Status.StartTime != nil {
			pi.Started = pod.Status.StartTime.UTC().Format(time.RFC3339)
		}
		for _, cs := range pod.Status.ContainerStatuses {
			pi.Ready = pi.Ready || cs.Ready
			pi.Restarts += cs.RestartCount
			if t := cs.LastTerminationState.Terminated; t != nil {
				pi.LastState = fmt.Sprintf("%s (exit %d) at %s", t.Reason, t.ExitCode, t.FinishedAt.UTC().Format(time.RFC3339))
			}
			if w := cs.State.Waiting; w != nil {
				pi.Waiting = strings.TrimSpace(w.Reason + ": " + w.Message)
			}
		}
		d.Pods = append(d.Pods, pi)
	}
	evs, err := p.Kube.CoreV1().Events(ns).List(ctx, metav1.ListOptions{})
	if err == nil {
		items := evs.Items
		sort.Slice(items, func(i, j int) bool { return eventTime(&items[i]).After(eventTime(&items[j])) })
		for i := range items {
			e := &items[i]
			n := e.InvolvedObject.Name
			if !objs[n] && !strings.HasPrefix(n, name+"-") {
				continue
			}
			d.Events = append(d.Events, Event{Time: eventTime(e).UTC().Format(time.RFC3339), Type: e.Type,
				Object: e.InvolvedObject.Kind + "/" + n, Reason: e.Reason, Message: e.Message})
			if len(d.Events) == 20 {
				break
			}
		}
	}
	return d, nil
}

func eventTime(e *corev1.Event) time.Time {
	switch {
	case !e.LastTimestamp.IsZero():
		return e.LastTimestamp.Time
	case !e.EventTime.IsZero():
		return e.EventTime.Time
	}
	return e.CreationTimestamp.Time
}

func (p *Portal) pods(ctx context.Context, ns, app string) ([]corev1.Pod, error) {
	l, err := p.Kube.CoreV1().Pods(ns).List(ctx, metav1.ListOptions{LabelSelector: controller.AppLabel + "=" + app})
	if err != nil {
		return nil, err
	}
	sort.Slice(l.Items, func(i, j int) bool { return l.Items[i].CreationTimestamp.After(l.Items[j].CreationTimestamp.Time) })
	return l.Items, nil
}

type PodLog struct {
	Pod  string `json:"pod"`
	Log  string `json:"log"`
	Note string `json:"note,omitempty"`
}

func (p *Portal) logs(ctx context.Context, tenant, app string, tail int64, previous bool, since time.Duration) ([]PodLog, error) {
	ns := "t-" + tenant
	pods, err := p.pods(ctx, ns, app)
	if err != nil {
		return nil, err
	}
	if len(pods) == 0 {
		return nil, fmt.Errorf("%s has no pods (paused, never deployed, or still being created)", app)
	}
	out := []PodLog{}
	for _, pod := range pods {
		opts := &corev1.PodLogOptions{Container: "app", TailLines: &tail, Previous: previous, Timestamps: true}
		if since > 0 {
			s := int64(since.Seconds())
			opts.SinceSeconds = &s
		}
		b, err := p.Kube.CoreV1().Pods(ns).GetLogs(pod.Name, opts).DoRaw(ctx)
		pl := PodLog{Pod: pod.Name, Log: string(b)}
		if err != nil {
			pl.Log, pl.Note = "", err.Error()
		}
		out = append(out, pl)
	}
	return out, nil
}

// restart rolls the app's pods one by one (as `kubectl rollout restart`):
// the Deployment's template gets a timestamp annotation, which famd owns
// as its own field manager, so the controller's applies leave it alone.
func (p *Portal) restart(ctx context.Context, tenant, app, who string) error {
	patch := fmt.Sprintf(`{"spec":{"template":{"metadata":{"annotations":{"fam.nel.family/restarted-at":%q,"fam.nel.family/restarted-by":%q}}}}}`,
		time.Now().UTC().Format(time.RFC3339), who)
	_, err := p.Kube.AppsV1().Deployments("t-"+tenant).Patch(ctx, app, types.StrategicMergePatchType, []byte(patch),
		metav1.PatchOptions{FieldManager: "famd-restart"})
	return err
}
