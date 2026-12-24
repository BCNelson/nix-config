package docs

import (
	"regexp"
	"strings"
	"testing"

	"sigs.k8s.io/yaml"
)

func TestPagesLoad(t *testing.T) {
	if len(Pages()) < 10 {
		t.Fatalf("only %d pages", len(Pages()))
	}
	if Pages()[0].Slug != "start" {
		t.Errorf("the first page is %s, not start", Pages()[0].Slug)
	}
	if Get("sign-in.md") == nil || Get("nope") != nil {
		t.Error("Get")
	}
}

var (
	link        = regexp.MustCompile(`\]\(([^)\s]+)\)`)
	placeholder = regexp.MustCompile(`\{\{[^}]*\}\}`)
	yamlBlock   = regexp.MustCompile("(?s)```yaml\n(.*?)```")
)

// Every link between pages goes to a page that exists, and to a section it
// has.
func TestLinksResolve(t *testing.T) {
	for _, p := range append(Pages(), &Page{Slug: "guide", Body: guide}) {
		for _, m := range link.FindAllStringSubmatch(p.Body, -1) {
			target := m[1]
			if strings.HasPrefix(target, "http") || strings.HasPrefix(target, "{{") {
				continue
			}
			slug, anchor, _ := strings.Cut(target, "#")
			to := p
			if slug != "" {
				if to = Get(slug); to == nil {
					t.Errorf("%s links to %s: no such page", p.Slug, target)
					continue
				}
			}
			if anchor != "" && !hasAnchor(to, anchor) {
				t.Errorf("%s links to %s: no section #%s (it has %v)", p.Slug, target, anchor, to.Headings())
			}
		}
	}
}

func hasAnchor(p *Page, a string) bool {
	for _, s := range p.Sections() {
		if s.Anchor == a {
			return true
		}
	}
	return false
}

func TestOnlyKnownPlaceholders(t *testing.T) {
	known := map[string]bool{"{{server}}": true, "{{domain}}": true, "{{forgejo}}": true}
	for _, p := range append(Pages(), &Page{Slug: "guide", Body: guide + "\n" + "title"}) {
		for _, ph := range placeholder.FindAllString(p.Title+p.Summary+p.Body, -1) {
			if !known[ph] && !strings.Contains(ph, "forgejo.token") {
				t.Errorf("%s: unknown placeholder %s", p.Slug, ph)
			}
		}
	}
	g := Guide(Vars{Server: "https://fam.example/", Domain: "apps.example", Forgejo: "https://git.example"})
	if strings.Contains(g, "{{server}}") || !strings.Contains(g, "https://fam.example/docs") || !strings.Contains(g, "<app>-<tenant>.apps.example") {
		t.Error("Guide doesn't expand its placeholders")
	}
}

// App file examples use only real settings (a typo in a doc is a deploy
// that fails for whoever copies it).
func TestYAMLExamplesUseRealSettings(t *testing.T) {
	settings := map[string]bool{"port": true, "env": true, "auth": true, "replicas": true, "healthPath": true,
		"healthCheck": true, "resources": true, "volumes": true, "command": true, "args": true, "access": true,
		"image": true, "build": true, "name": true, "host": true}
	for _, p := range append(Pages(), &Page{Slug: "guide", Body: guide}) {
		for _, m := range yamlBlock.FindAllStringSubmatch(p.Body, -1) {
			var doc map[string]any
			if err := yaml.Unmarshal([]byte(m[1]), &doc); err != nil {
				continue // alternatives shown side by side (auth: public / auth: optional)
			}
			for k := range doc {
				if !settings[k] {
					t.Errorf("%s: an example uses %q, which isn't an app setting", p.Slug, k)
				}
			}
		}
	}
}

func TestSections(t *testing.T) {
	p := Get("sign-in")
	s, ok := p.Section("Group changes")
	if !ok || !strings.HasPrefix(s, "## Group changes") || strings.Contains(s, "Testing locally") {
		t.Fatalf("Section by heading: %q", s)
	}
	if s2, _ := p.Section("group-changes"); s2 != s {
		t.Error("Section by anchor")
	}
	if s3, _ := p.Section("group"); s3 != s {
		t.Error("Section by part of a heading")
	}
	// A ## section takes its ### sections with it.
	d, _ := Get("data").Section("which database")
	if !strings.Contains(d, "### Postgres next to your app") || strings.Contains(d, "## Files people upload") {
		t.Errorf("nested sections: %q", d)
	}
	// Headings inside code blocks are code, not sections.
	for _, h := range Get("guestbook").Headings() {
		if strings.Contains(h, "import") {
			t.Errorf("a code block line became a section: %q", h)
		}
	}
}

func TestAnchor(t *testing.T) {
	for in, want := range map[string]string{
		"1. Install fam":                       "1-install-fam",
		"Sign-in and sign-out links":           "sign-in-and-sign-out-links",
		"It works on my computer but not here": "it-works-on-my-computer-but-not-here",
		"The page says \"unavailable\"":        "the-page-says-unavailable",
	} {
		if got := Anchor(in); got != want {
			t.Errorf("Anchor(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestSearch(t *testing.T) {
	for q, want := range map[string]string{
		"postgres":            "data",
		"oom killed memory":   "troubleshooting",
		"X-Fam-Groups":        "sign-in",
		"install on windows":  "start",
		"own domain dns":      "domains",
		"claude code connect": "agents",
		"replicas":            "app-yaml",
		"undo a deploy":       "deploying",
		"quota":               "limits",
	} {
		hits := Search(q, 3)
		found := false
		for _, h := range hits {
			found = found || h.Slug == want
		}
		if !found {
			t.Errorf("search %q: want %s in the top 3, got %+v", q, want, hits)
		}
	}
	if len(Search("", 5)) != 0 {
		t.Error("an empty search finds nothing")
	}
}
