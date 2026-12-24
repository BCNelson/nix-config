// Package docsweb serves the documentation pages (package docs) as HTML,
// and as Markdown for `fam docs`.
//
//	GET /docs                   the index
//	GET /docs/{page}            a page
//	GET /docs/search?q=...      search results
//	GET /docs.md                the index, as text
//	GET /docs/{page}.md         a page (?section= for one section), as Markdown
//	GET /docs/search.json?q=... search results, as JSON
//
// It is its own package so the fam CLI, which reads the pages through famd,
// doesn't carry a Markdown renderer.
package docsweb

import (
	"bytes"
	"encoding/json"
	"fmt"
	"html/template"
	"net/http"
	"strings"
	"sync"

	"github.com/yuin/goldmark"
	"github.com/yuin/goldmark/ast"
	"github.com/yuin/goldmark/extension"
	"github.com/yuin/goldmark/parser"

	"fam/internal/docs"
)

// Handler serves the docs. Allow decides whether a request may read them;
// when it says no, Deny answers instead (a sign-in redirect, a 401).
type Handler struct {
	Vars  docs.Vars
	Allow func(*http.Request) bool
	Deny  func(http.ResponseWriter, *http.Request)

	once  sync.Once
	pages map[string]template.HTML // rendered, by slug
}

func (h *Handler) Routes(mux *http.ServeMux) {
	mux.HandleFunc("GET /docs", h.guard(h.index))
	mux.HandleFunc("GET /docs/{$}", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/docs", http.StatusMovedPermanently)
	})
	mux.HandleFunc("GET /docs.md", h.guard(h.indexText))
	mux.HandleFunc("GET /docs/search", h.guard(h.search))
	mux.HandleFunc("GET /docs/search.json", h.guard(h.searchJSON))
	mux.HandleFunc("GET /docs/{page}", h.guard(h.page))
}

func (h *Handler) guard(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if h.Allow != nil && !h.Allow(r) {
			h.Deny(w, r)
			return
		}
		next(w, r)
	}
}

var md = goldmark.New(
	goldmark.WithExtensions(extension.GFM),
	goldmark.WithParserOptions(parser.WithAutoHeadingID()),
)

// anchors gives headings the ids docs.Anchor computes, so links into a
// section (in pages, search results and MCP answers) match the HTML.
type anchors map[string]int

func (a anchors) Generate(value []byte, _ ast.NodeKind) []byte {
	id := docs.Anchor(string(value))
	if id == "" {
		id = "section"
	}
	n := a[id]
	a[id]++
	if n > 0 {
		id = fmt.Sprintf("%s-%d", id, n)
	}
	return []byte(id)
}

func (a anchors) Put(value []byte) { a[string(value)]++ }

// Render turns a page's Markdown (placeholders expanded) into HTML.
func Render(src string) (template.HTML, error) {
	var b bytes.Buffer
	ctx := parser.NewContext(parser.WithIDs(anchors{}))
	if err := md.Convert([]byte(src), &b, parser.WithContext(ctx)); err != nil {
		return "", err
	}
	return template.HTML(b.String()), nil //nolint:gosec // our own pages; raw HTML in them is not rendered
}

func (h *Handler) render() {
	h.pages = map[string]template.HTML{}
	for _, p := range docs.Pages() {
		body, err := Render(h.Vars.Expand(p.Body))
		if err != nil {
			body = template.HTML("<p>This page failed to render: " + template.HTMLEscapeString(err.Error()) + "</p>")
		}
		h.pages[p.Slug] = body
	}
}

type navItem struct {
	Slug, Title, Summary string
	Current              bool
}

type navGroup struct {
	Title string
	Items []navItem
}

type view struct {
	Title   string
	Nav     []navGroup
	Body    template.HTML
	Query   string
	Hits    []docs.Hit
	Index   bool
	Search  bool
	Server  string
	Forgejo string
}

func (h *Handler) nav(current string) []navGroup {
	var out []navGroup
	for _, p := range docs.Pages() {
		title := docs.KindTitle(p.Kind)
		if len(out) == 0 || out[len(out)-1].Title != title {
			out = append(out, navGroup{Title: title})
		}
		g := &out[len(out)-1]
		g.Items = append(g.Items, navItem{Slug: p.Slug, Title: h.Vars.Expand(p.Title),
			Summary: h.Vars.Expand(p.Summary), Current: p.Slug == current})
	}
	return out
}

func (h *Handler) show(w http.ResponseWriter, code int, v view) {
	v.Server = strings.TrimRight(h.Vars.Server, "/")
	v.Forgejo = strings.TrimRight(h.Vars.Forgejo, "/")
	var b bytes.Buffer
	if err := layout.Execute(&b, v); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "private, max-age=60")
	w.WriteHeader(code)
	_, _ = w.Write(b.Bytes())
}

func (h *Handler) index(w http.ResponseWriter, _ *http.Request) {
	h.show(w, http.StatusOK, view{Title: "Family cluster docs", Nav: h.nav(""), Index: true})
}

func (h *Handler) page(w http.ResponseWriter, r *http.Request) {
	slug := r.PathValue("page")
	if strings.HasSuffix(slug, ".md") {
		h.pageText(w, r)
		return
	}
	p := docs.Get(slug)
	if p == nil {
		h.notFound(w, slug)
		return
	}
	h.once.Do(h.render)
	h.show(w, http.StatusOK, view{Title: h.Vars.Expand(p.Title), Nav: h.nav(p.Slug), Body: h.pages[p.Slug]})
}

func (h *Handler) notFound(w http.ResponseWriter, slug string) {
	body := template.HTML("<h1>No such page</h1><p>There's no page called <code>" +
		template.HTMLEscapeString(slug) + "</code>. The list is on the left, or <a href=\"/docs\">here</a>.</p>")
	h.show(w, http.StatusNotFound, view{Title: "No such page", Nav: h.nav(""), Body: body})
}

func (h *Handler) search(w http.ResponseWriter, r *http.Request) {
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	hits := docs.Search(q, 20)
	for i := range hits {
		hits[i].Page = h.Vars.Expand(hits[i].Page)
		hits[i].Snippet = h.Vars.Expand(hits[i].Snippet)
	}
	h.show(w, http.StatusOK, view{Title: "Search", Nav: h.nav(""), Query: q, Hits: hits, Search: true})
}

func text(w http.ResponseWriter, code int, s string) {
	w.Header().Set("Content-Type", "text/markdown; charset=utf-8")
	w.WriteHeader(code)
	_, _ = w.Write([]byte(s))
}

func (h *Handler) indexText(w http.ResponseWriter, _ *http.Request) {
	text(w, http.StatusOK, h.Vars.Expand(docs.Index()))
}

func (h *Handler) pageText(w http.ResponseWriter, r *http.Request) {
	slug := strings.TrimSuffix(r.PathValue("page"), ".md")
	p := docs.Get(slug)
	if p == nil {
		text(w, http.StatusNotFound, fmt.Sprintf("No page %q. The pages:\n\n%s", slug, h.Vars.Expand(docs.Index())))
		return
	}
	if sec := r.URL.Query().Get("section"); sec != "" {
		s, ok := p.Section(sec)
		if !ok {
			text(w, http.StatusNotFound, fmt.Sprintf("No section %q in %s. Its sections:\n\n%s\n", sec, slug,
				strings.Join(p.Headings(), "\n")))
			return
		}
		text(w, http.StatusOK, h.Vars.Expand(s)+"\n")
		return
	}
	text(w, http.StatusOK, h.Vars.Expand(p.Body))
}

func (h *Handler) searchJSON(w http.ResponseWriter, r *http.Request) {
	hits := docs.Search(r.URL.Query().Get("q"), 10)
	for i := range hits {
		hits[i].Page = h.Vars.Expand(hits[i].Page)
		hits[i].Snippet = h.Vars.Expand(hits[i].Snippet)
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"hits": hits})
}

var layout = template.Must(template.New("docs").Parse(`<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{{.Title}}</title>
<style>
:root { --fg: #1d1d1f; --muted: #5f6368; --line: #e3e3e6; --bg: #fff; --side: #f6f6f8; --accent: #2b5fd9; --code: #f3f3f5; }
@media (prefers-color-scheme: dark) {
  :root { --fg: #e8e8ea; --muted: #a0a0a8; --line: #33343a; --bg: #17181b; --side: #1e1f23; --accent: #8fb0ff; --code: #24252a; }
}
* { box-sizing: border-box; }
body { margin: 0; font: 16px/1.6 system-ui, -apple-system, "Segoe UI", sans-serif; color: var(--fg); background: var(--bg); }
a { color: var(--accent); }
.wrap { display: grid; grid-template-columns: 17rem minmax(0, 1fr); min-height: 100vh; }
nav { background: var(--side); border-right: 1px solid var(--line); padding: 1.5rem 1.25rem; }
nav .home { font-weight: 650; color: var(--fg); text-decoration: none; font-size: 1.05rem; }
nav h2 { font-size: .75rem; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); margin: 1.5rem 0 .4rem; }
nav ul { list-style: none; margin: 0; padding: 0; }
nav li a { display: block; padding: .2rem .5rem; margin: 0 -.5rem; border-radius: 6px; color: var(--fg); text-decoration: none; font-size: .95rem; }
nav li a:hover { background: var(--line); }
nav li a[aria-current] { background: var(--accent); color: var(--bg); }
form.search input { width: 100%; padding: .45rem .6rem; border: 1px solid var(--line); border-radius: 6px; background: var(--bg); color: var(--fg); font: inherit; margin-top: 1rem; }
main { padding: 2rem 2.5rem 4rem; max-width: 50rem; }
h1 { font-size: 2rem; line-height: 1.2; margin: .5rem 0 1rem; }
h2 { margin-top: 2.2rem; padding-top: .5rem; border-top: 1px solid var(--line); }
h3 { margin-top: 1.6rem; }
code { font: .9em ui-monospace, "SF Mono", Menlo, Consolas, monospace; background: var(--code); padding: .1em .3em; border-radius: 4px; }
pre { background: var(--code); padding: .9rem 1rem; border-radius: 8px; overflow-x: auto; line-height: 1.45; }
pre code { background: none; padding: 0; }
table { border-collapse: collapse; width: 100%; margin: 1rem 0; font-size: .95rem; }
th, td { border-bottom: 1px solid var(--line); padding: .45rem .6rem; text-align: left; vertical-align: top; }
blockquote { margin: 1rem 0; padding: .2rem 1rem; border-left: 3px solid var(--accent); color: var(--muted); }
.cards { display: grid; gap: .75rem; grid-template-columns: repeat(auto-fill, minmax(16rem, 1fr)); margin: 1rem 0 2rem; }
.card { display: block; border: 1px solid var(--line); border-radius: 10px; padding: .9rem 1rem; text-decoration: none; color: var(--fg); }
.card:hover { border-color: var(--accent); }
.card b { display: block; color: var(--accent); margin-bottom: .2rem; }
.card span, .hit p { color: var(--muted); font-size: .93rem; }
.hit { margin: 1.2rem 0; }
.hit a { font-weight: 600; }
.top { display: none; gap: 1rem; align-items: center; justify-content: space-between; margin-bottom: 1rem; font-size: .95rem; }
.top a { color: var(--fg); font-weight: 650; text-decoration: none; }
@media (max-width: 50rem) {
  .wrap { grid-template-columns: 1fr; }
  nav { border-right: 0; border-top: 1px solid var(--line); order: 2; }
  main { order: 1; }
  .top { display: flex; }
  main { padding: 1.5rem 1.25rem 3rem; }
}
</style>
<div class="wrap">
<nav id="menu">
  <a class="home" href="/docs">Family cluster docs</a>
  <form class="search" action="/docs/search"><input type="search" name="q" placeholder="Search" value="{{.Query}}" aria-label="Search the docs"></form>
  {{range .Nav}}<h2>{{.Title}}</h2><ul>{{range .Items}}<li><a href="/docs/{{.Slug}}"{{if .Current}} aria-current="page"{{end}}>{{.Title}}</a></li>{{end}}</ul>{{end}}
  <h2>Links</h2><ul><li><a href="{{.Forgejo}}">Forgejo</a></li><li><a href="{{.Server}}/">Your account</a></li></ul>
</nav>
<main>
<div class="top"><a href="/docs">Family cluster docs</a><a href="#menu" style="color:var(--accent);font-weight:400">All pages ↓</a></div>
{{if .Index}}
  <h1>Family cluster docs</h1>
  <p>Host your own apps and websites on the family server: write the code (or have an AI agent write it), push it, and it's live. New here? Start with the first tutorial.</p>
  {{range .Nav}}<h2>{{.Title}}</h2><div class="cards">{{range .Items}}<a class="card" href="/docs/{{.Slug}}"><b>{{.Title}}</b><span>{{.Summary}}</span></a>{{end}}</div>{{end}}
{{else if .Search}}
  <h1>Search</h1>
  {{if not .Query}}<p>Type what you're looking for in the box.</p>
  {{else if not .Hits}}<p>Nothing matches “{{.Query}}”. Try other words, or browse the pages on the left.</p>
  {{else}}{{range .Hits}}<div class="hit"><a href="/docs/{{.Slug}}{{if .Anchor}}#{{.Anchor}}{{end}}">{{.Page}}{{if .Section}}: {{.Section}}{{end}}</a><p>{{.Snippet}}</p></div>{{end}}{{end}}
{{else}}
  {{.Body}}
{{end}}
</main>
</div>
</html>
`))
