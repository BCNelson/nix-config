package portal

import (
	"context"
	"fmt"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"fam/internal/docs"
)

type readDocArg struct {
	Page    string `json:"page" jsonschema:"the page's name, as list_docs or search_docs gives it (e.g. sign-in)"`
	Section string `json:"section,omitempty" jsonschema:"optional: one section's heading or anchor (e.g. Group changes); the whole page when empty"`
}

type searchDocsArg struct {
	Query string `json:"query" jsonschema:"what to look for, in plain words (e.g. postgres password, app keeps restarting)"`
}

type newAppArg struct {
	Idea string `json:"idea" jsonschema:"what the app should do, in plain words"`
}

type fixAppArg struct {
	App string `json:"app" jsonschema:"the app that isn't working"`
}

func (p *Portal) docVars() docs.Vars {
	return docs.Vars{Server: p.OAuth.SSO.PublicURL, Domain: p.Domain, Forgejo: p.ForgejoURL}
}

// DocsResourceURI is the MCP resource for a page ("guide" is the platform
// guide).
func DocsResourceURI(slug string) string { return "fam://docs/" + slug }

func textResult(s string) *mcp.CallToolResult {
	return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: s}}}
}

// addDocs registers the documentation tools, one resource per page, and the
// starting-point prompts.
func (p *Portal) addDocs(s *mcp.Server, ro *mcp.ToolAnnotations) {
	v := p.docVars()

	mcp.AddTool(s, &mcp.Tool{Name: "platform_guide", Annotations: ro,
		Description: "How apps on the family cluster are built and deployed: repository layout, deploy/app.yaml reference (port, env, volumes, sign-in), the CI workflow, limits, and how to debug. Read it before writing or changing an app; it ends with the list of documentation pages."},
		func(context.Context, *mcp.CallToolRequest, struct{}) (*mcp.CallToolResult, any, error) {
			return textResult(docs.Guide(v) + "\n## Documentation pages (read_doc)\n\n" + v.Expand(docs.Index())), nil, nil
		})

	mcp.AddTool(s, &mcp.Tool{Name: "list_docs", Annotations: ro,
		Description: "Every documentation page (tutorials, guides, reference): its name for read_doc, title and summary."},
		func(context.Context, *mcp.CallToolRequest, struct{}) (*mcp.CallToolResult, any, error) {
			type entry struct {
				Page    string `json:"page"`
				Kind    string `json:"kind"`
				Title   string `json:"title"`
				Summary string `json:"summary"`
			}
			var out []entry
			for _, pg := range docs.Pages() {
				out = append(out, entry{pg.Slug, pg.Kind, v.Expand(pg.Title), v.Expand(pg.Summary)})
			}
			return nil, map[string]any{"pages": out, "web": strings.TrimRight(v.Server, "/") + "/docs"}, nil
		})

	mcp.AddTool(s, &mcp.Tool{Name: "read_doc", Annotations: ro,
		Description: "One documentation page as Markdown, or one section of it. Pages link to each other by name: [Sign-in](sign-in) is read_doc page=sign-in, and data#backups is page=data section=backups."},
		func(_ context.Context, _ *mcp.CallToolRequest, in readDocArg) (*mcp.CallToolResult, any, error) {
			page, sec, _ := strings.Cut(in.Page, "#")
			if in.Section != "" {
				sec = in.Section
			}
			pg := docs.Get(page)
			if pg == nil {
				return nil, nil, fmt.Errorf("no page %q; the pages are:\n%s", page, v.Expand(docs.Index()))
			}
			if sec == "" {
				return textResult(v.Expand(pg.Body)), nil, nil
			}
			t, ok := pg.Section(sec)
			if !ok {
				return nil, nil, fmt.Errorf("no section %q in %s; its sections are:\n%s", sec, pg.Slug, strings.Join(pg.Headings(), "\n"))
			}
			return textResult(v.Expand(t)), nil, nil
		})

	mcp.AddTool(s, &mcp.Tool{Name: "search_docs", Annotations: ro,
		Description: "Search the documentation. Returns the best-matching sections, each with the page and section to pass to read_doc and a short snippet."},
		func(_ context.Context, _ *mcp.CallToolRequest, in searchDocsArg) (*mcp.CallToolResult, any, error) {
			hits := docs.Search(in.Query, 8)
			for i := range hits {
				hits[i].Page = v.Expand(hits[i].Page)
				hits[i].Snippet = v.Expand(hits[i].Snippet)
			}
			out := map[string]any{"hits": hits}
			if len(hits) == 0 {
				out["note"] = "nothing matched; try other words, or list_docs"
			}
			return nil, out, nil
		})

	res := func(slug, title, desc, text string) {
		uri := DocsResourceURI(slug)
		s.AddResource(&mcp.Resource{URI: uri, Name: slug, Title: title, Description: desc, MIMEType: "text/markdown"},
			func(context.Context, *mcp.ReadResourceRequest) (*mcp.ReadResourceResult, error) {
				return &mcp.ReadResourceResult{Contents: []*mcp.ResourceContents{{URI: uri, MIMEType: "text/markdown", Text: text}}}, nil
			})
	}
	res("guide", "Platform guide", "The short version of how apps work on the family cluster.", docs.Guide(v))
	for _, pg := range docs.Pages() {
		res(pg.Slug, v.Expand(pg.Title), v.Expand(pg.Summary), v.Expand(pg.Body))
	}

	s.AddPrompt(&mcp.Prompt{Name: "new_app", Title: "Make a new app",
		Description: "Plan, build and deploy a new app on the family cluster from a description.",
		Arguments:   []*mcp.PromptArgument{{Name: "idea", Description: "what the app should do", Required: true}}},
		func(_ context.Context, req *mcp.GetPromptRequest) (*mcp.GetPromptResult, error) {
			idea := strings.TrimSpace(req.Params.Arguments["idea"])
			if idea == "" {
				return nil, fmt.Errorf("say what the app should do")
			}
			return userPrompt("Make a new app", fmt.Sprintf(`I'd like a new app on the family cluster: %s

Please:
1. Read the platform guide (platform_guide), and any documentation pages the app needs (search_docs, read_doc): sign-in if it's for certain people, storing data if it keeps anything.
2. Tell me your plan in a few plain sentences: what it will do, who can use it, whether it keeps data. Suggest a short name for it, and wait for me to agree.
3. Create it with `+"`fam new <name>`"+` (in a terminal, in the folder where I keep my projects), then write the code and deploy/app.yaml.
4. Commit and push to main, then check app_status until it's live. If the deploy fails, read why (the deploy job's log, app_status, app_logs), fix it and push again.
5. Give me its address, and tell me briefly how to change it later.`, idea)), nil
		})

	s.AddPrompt(&mcp.Prompt{Name: "fix_app", Title: "Fix an app",
		Description: "Find out why an app on the family cluster isn't working, and fix it.",
		Arguments:   []*mcp.PromptArgument{{Name: "app", Description: "the app that isn't working", Required: true}}},
		func(_ context.Context, req *mcp.GetPromptRequest) (*mcp.GetPromptResult, error) {
			app := strings.TrimSpace(req.Params.Arguments["app"])
			if app == "" {
				return nil, fmt.Errorf("say which app")
			}
			return userPrompt("Fix an app", fmt.Sprintf(`My app %q on the family cluster isn't working.

Please:
1. Look at app_status and app_logs for it (previous=true if it's been restarting), and the troubleshooting page (read_doc troubleshooting).
2. Tell me in plain words what's wrong.
3. If the fix is in the app's code or deploy/app.yaml: get the repository (`+"`fam clone %s`"+` if it isn't here already), fix it, commit, push, and check app_status until it's live again.
4. If it's something only Bradley can fix (quota, a domain, a secret, the platform itself), say so and tell me what to ask him.`, app, app)), nil
		})
}

func userPrompt(desc, text string) *mcp.GetPromptResult {
	return &mcp.GetPromptResult{Description: desc,
		Messages: []*mcp.PromptMessage{{Role: "user", Content: &mcp.TextContent{Text: text}}}}
}
