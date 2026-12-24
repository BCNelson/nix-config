// Package docs holds what family members and their agents read: the
// documentation pages (served by famd at /docs, by the MCP server's docs
// tools and resources, and by `fam docs`), the platform guide (each new
// repository's AGENTS.md, and the MCP platform_guide tool), and the starter
// repository `fam new` creates.
//
// Pages are Markdown with a small front matter block. They name the
// deployment's own addresses with {{server}} (famd), {{domain}} (the apps
// domain) and {{forgejo}}; Vars.Expand fills them in.
package docs

import (
	"embed"
	"fmt"
	"io/fs"
	"path"
	"sort"
	"strconv"
	"strings"
)

//go:embed guide.md
var guide string

//go:embed all:template
var Template embed.FS

//go:embed pages/*.md
var pageFS embed.FS

// Vars are the addresses a page names.
type Vars struct {
	Server  string // famd, e.g. https://fam.apps.nel.family
	Domain  string // apps domain, e.g. apps.nel.family
	Forgejo string // e.g. https://git.bcnelson.dev
}

// Expand fills in a page's placeholders.
func (v Vars) Expand(s string) string {
	return strings.NewReplacer(
		"{{server}}", strings.TrimRight(v.Server, "/"),
		"{{domain}}", v.Domain,
		"{{forgejo}}", strings.TrimRight(v.Forgejo, "/"),
	).Replace(s)
}

// Guide is the platform guide: the short version of everything, for agents.
func Guide(v Vars) string { return v.Expand(guide) }

// Kinds, in the order the index lists them.
const (
	KindTutorial  = "tutorial"
	KindGuide     = "guide"
	KindReference = "reference"
)

var kindOrder = map[string]int{KindTutorial: 0, KindGuide: 1, KindReference: 2}

// KindTitle is how the index heads each kind.
func KindTitle(kind string) string {
	switch kind {
	case KindTutorial:
		return "Tutorials"
	case KindGuide:
		return "Guides"
	default:
		return "Reference"
	}
}

// Page is one documentation page.
type Page struct {
	Slug    string `json:"slug"`
	Title   string `json:"title"`
	Summary string `json:"summary"`
	Kind    string `json:"kind"`
	order   int
	Body    string `json:"-"` // Markdown, placeholders unexpanded, starting with the # title
}

// Section is a part of a page under one heading (## or ###), or the page's
// opening text when Heading is empty.
type Section struct {
	Heading string
	Anchor  string
	Level   int
	Text    string // including its heading line
}

var pages = mustLoad()

func mustLoad() []*Page {
	ps, err := load(pageFS)
	if err != nil {
		panic(err)
	}
	return ps
}

func load(fsys fs.FS) ([]*Page, error) {
	files, err := fs.Glob(fsys, "pages/*.md")
	if err != nil {
		return nil, err
	}
	var out []*Page
	for _, f := range files {
		raw, err := fs.ReadFile(fsys, f)
		if err != nil {
			return nil, err
		}
		p, err := parse(strings.TrimSuffix(path.Base(f), ".md"), string(raw))
		if err != nil {
			return nil, fmt.Errorf("%s: %w", f, err)
		}
		out = append(out, p)
	}
	sort.SliceStable(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if kindOrder[a.Kind] != kindOrder[b.Kind] {
			return kindOrder[a.Kind] < kindOrder[b.Kind]
		}
		if a.order != b.order {
			return a.order < b.order
		}
		return a.Slug < b.Slug
	})
	return out, nil
}

func parse(slug, raw string) (*Page, error) {
	rest, ok := strings.CutPrefix(raw, "---\n")
	if !ok {
		return nil, fmt.Errorf("no front matter")
	}
	head, body, ok := strings.Cut(rest, "\n---\n")
	if !ok {
		return nil, fmt.Errorf("front matter isn't closed")
	}
	p := &Page{Slug: slug, Body: strings.TrimLeft(body, "\n")}
	for _, line := range strings.Split(head, "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		v = strings.TrimSpace(v)
		switch strings.TrimSpace(k) {
		case "title":
			p.Title = v
		case "summary":
			p.Summary = v
		case "kind":
			p.Kind = v
		case "order":
			n, err := strconv.Atoi(v)
			if err != nil {
				return nil, fmt.Errorf("order: %w", err)
			}
			p.order = n
		}
	}
	if p.Title == "" || p.Summary == "" {
		return nil, fmt.Errorf("title and summary are required")
	}
	if _, ok := kindOrder[p.Kind]; !ok {
		return nil, fmt.Errorf("kind %q is not tutorial, guide or reference", p.Kind)
	}
	if !strings.HasPrefix(p.Body, "# ") {
		return nil, fmt.Errorf("the body must start with the page's # title")
	}
	return p, nil
}

// Pages lists every page, tutorials first.
func Pages() []*Page { return pages }

// Get finds a page by slug (a trailing .md is ignored).
func Get(slug string) *Page {
	slug = strings.TrimSuffix(strings.Trim(slug, "/ "), ".md")
	for _, p := range pages {
		if p.Slug == slug {
			return p
		}
	}
	return nil
}

// Index is the list of pages as Markdown, for agents and the terminal.
func Index() string {
	var b strings.Builder
	kind := ""
	for _, p := range pages {
		if p.Kind != kind {
			kind = p.Kind
			fmt.Fprintf(&b, "\n%s:\n", KindTitle(kind))
		}
		fmt.Fprintf(&b, "  %-20s %s: %s\n", p.Slug, p.Title, p.Summary)
	}
	return strings.TrimLeft(b.String(), "\n")
}

// Sections splits the page at its ## and ### headings (not inside code
// blocks).
func (p *Page) Sections() []Section {
	var out []Section
	cur := Section{}
	var b strings.Builder
	fence := false
	flush := func() {
		cur.Text = strings.TrimSpace(b.String())
		if cur.Text != "" {
			out = append(out, cur)
		}
		b.Reset()
	}
	for _, line := range strings.SplitAfter(p.Body, "\n") {
		t := strings.TrimRight(line, "\n")
		if strings.HasPrefix(t, "```") {
			fence = !fence
		}
		if !fence && (strings.HasPrefix(t, "## ") || strings.HasPrefix(t, "### ")) {
			flush()
			level := 2
			if strings.HasPrefix(t, "### ") {
				level = 3
			}
			h := strings.TrimSpace(strings.TrimLeft(t, "#"))
			cur = Section{Heading: h, Anchor: Anchor(h), Level: level}
		}
		b.WriteString(line)
	}
	flush()
	return out
}

// Section finds one section by its heading or anchor, case ignored, or
// else the first whose heading contains the words. A ## section includes
// the ### sections under it.
func (p *Page) Section(name string) (string, bool) {
	want := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(name), "#"))
	if want == "" {
		return "", false
	}
	secs := p.Sections()
	at := -1
	for i, s := range secs {
		if s.Heading != "" && (strings.ToLower(s.Heading) == want || s.Anchor == Anchor(want)) {
			at = i
			break
		}
	}
	for i, s := range secs {
		if at < 0 && s.Heading != "" && strings.Contains(s.Anchor, Anchor(want)) {
			at = i
		}
	}
	for i, s := range secs {
		if i != at {
			continue
		}
		text := s.Text
		for _, sub := range secs[i+1:] {
			if sub.Level <= s.Level {
				break
			}
			text += "\n\n" + sub.Text
		}
		return text, true
	}
	return "", false
}

// Headings lists a page's section headings, for "which section?" answers.
func (p *Page) Headings() []string {
	var out []string
	for _, s := range p.Sections() {
		if s.Heading != "" {
			out = append(out, strings.Repeat("  ", s.Level-2)+s.Heading)
		}
	}
	return out
}

// Anchor is the id a heading gets in the HTML pages (famd's docs renderer
// uses this same function): lowercase letters and digits, everything else
// one dash.
func Anchor(heading string) string {
	var b strings.Builder
	dash := false
	for _, r := range strings.ToLower(heading) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r > 127 {
			if dash && b.Len() > 0 {
				b.WriteByte('-')
			}
			b.WriteRune(r)
			dash = false
		} else {
			dash = true
		}
	}
	return b.String()
}
