package portal

import (
	"context"
	"fmt"
	"net/http"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"fam/internal/docs"
)

type tenantArg struct {
	Tenant string `json:"tenant,omitempty" jsonschema:"tenant (Forgejo organization); optional if you belong to only one"`
}

type appArg struct {
	Tenant string `json:"tenant,omitempty" jsonschema:"tenant (Forgejo organization); optional if you belong to only one"`
	App    string `json:"app" jsonschema:"the app's name (deploy/app.yaml is named after the repository; deploy/<name>.app.yaml is <name>)"`
}

type logsArg struct {
	Tenant       string `json:"tenant,omitempty" jsonschema:"tenant; optional if you belong to only one"`
	App          string `json:"app" jsonschema:"the app's name"`
	Tail         int64  `json:"tail,omitempty" jsonschema:"lines per pod, default 200, at most 2000"`
	Previous     bool   `json:"previous,omitempty" jsonschema:"the previous container's log: what a crashed app printed before it died"`
	SinceMinutes int    `json:"sinceMinutes,omitempty" jsonschema:"only lines from the last N minutes"`
}

func (p *Portal) mcpHandler() http.Handler {
	s := mcp.NewServer(&mcp.Implementation{Name: "family-cluster", Title: "Family cluster", Version: p.Version}, &mcp.ServerOptions{
		Instructions: "The family cluster hosts apps for Bradley's family on romeo. Apps deploy by pushing to main in their Forgejo repository (git.bcnelson.dev); these tools show what is running and why, and restart apps. Call platform_guide before creating or changing an app's repository.",
	})
	ro := &mcp.ToolAnnotations{ReadOnlyHint: true}

	mcp.AddTool(s, &mcp.Tool{Name: "platform_guide", Annotations: ro,
		Description: "How apps on the family cluster are built and deployed: repository layout, deploy/app.yaml reference (port, env, volumes, sign-in), the CI workflow, limits, and how to debug. Read it before writing or changing an app."},
		func(context.Context, *mcp.CallToolRequest, struct{}) (*mcp.CallToolResult, any, error) {
			return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: docs.Guide}}}, nil, nil
		})

	mcp.AddTool(s, &mcp.Tool{Name: "whoami", Annotations: ro,
		Description: "Who you are signed in as, your Authentik groups, and the tenants (Forgejo organizations) you can deploy to."},
		func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, any, error) {
			g := grantOf(ctx)
			return nil, map[string]any{"user": g.User, "email": g.Email, "groups": g.Groups, "tenants": p.tenantsOf(g.User),
				"forgejo": p.ForgejoURL, "appsDomain": p.Domain}, nil
		})

	mcp.AddTool(s, &mcp.Tool{Name: "list_apps", Annotations: ro,
		Description: "Every app in a tenant: URL, whether it is live, why not, and which commit is running."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in tenantArg) (*mcp.CallToolResult, any, error) {
			t, _, err := p.tenant(ctx, in.Tenant)
			if err != nil {
				return nil, nil, err
			}
			apps, err := p.apps(ctx, t)
			return nil, map[string]any{"apps": apps}, err
		})

	mcp.AddTool(s, &mcp.Tool{Name: "app_status", Annotations: ro,
		Description: "One app in detail: its state, its pods (restarts, why the last one ended, why one is waiting) and recent events. Start here when an app is down or a deploy failed."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in appArg) (*mcp.CallToolResult, any, error) {
			t, _, err := p.tenant(ctx, in.Tenant)
			if err != nil {
				return nil, nil, err
			}
			d, err := p.appDetail(ctx, t, in.App)
			return nil, d, err
		})

	mcp.AddTool(s, &mcp.Tool{Name: "app_logs", Annotations: ro,
		Description: "The app's output (stdout and stderr) from each of its pods. Use previous=true for what a crashed container printed before it died."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in logsArg) (*mcp.CallToolResult, any, error) {
			t, _, err := p.tenant(ctx, in.Tenant)
			if err != nil {
				return nil, nil, err
			}
			tail := in.Tail
			if tail <= 0 {
				tail = 200
			}
			tail = min(tail, 2000)
			l, err := p.logs(ctx, t, in.App, tail, in.Previous, time.Duration(in.SinceMinutes)*time.Minute)
			return nil, map[string]any{"pods": l}, err
		})

	mcp.AddTool(s, &mcp.Tool{Name: "restart_app",
		Annotations: &mcp.ToolAnnotations{DestructiveHint: ptr(false), IdempotentHint: true},
		Description: "Restart an app's pods one at a time (no downtime with one healthy pod). It runs the same image and settings: to change either, push to main."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in appArg) (*mcp.CallToolResult, any, error) {
			t, g, err := p.tenant(ctx, in.Tenant)
			if err != nil {
				return nil, nil, err
			}
			if err := p.restart(ctx, t, in.App, g.User); err != nil {
				return nil, nil, fmt.Errorf("restarting %s: %w", in.App, err)
			}
			return nil, map[string]any{"restarting": in.App, "check": "app_status shows the new pods coming up"}, nil
		})

	return mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return s }, &mcp.StreamableHTTPOptions{
		Stateless: true,
		// famd is reached through nginx, so every request arrives on
		// loopback with a public Host, which the SDK's DNS-rebinding guard
		// refuses. That guard protects ambient (cookie or no) auth on local
		// servers; /mcp takes only bearer tokens, which a rebinding page
		// can't have.
		DisableLocalhostProtection: true,
	})
}

func ptr[T any](v T) *T { return &v }
