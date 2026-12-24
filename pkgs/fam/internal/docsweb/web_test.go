package docsweb

import (
	"strings"
	"testing"

	"fam/internal/docs"
)

// The HTML's heading ids are the anchors docs computes, so links into a
// section (from pages, search and MCP answers) land on it.
func TestAnchorsMatch(t *testing.T) {
	v := docs.Vars{Server: "https://fam.test", Domain: "apps.test", Forgejo: "https://git.test"}
	for _, p := range docs.Pages() {
		html, err := Render(v.Expand(p.Body))
		if err != nil {
			t.Fatalf("%s: %v", p.Slug, err)
		}
		for _, s := range p.Sections() {
			if s.Heading != "" && !strings.Contains(string(html), `id="`+s.Anchor+`"`) {
				t.Errorf("%s: no id=%q in the HTML for %q", p.Slug, s.Anchor, s.Heading)
			}
		}
		if strings.Contains(string(html), "{{") {
			t.Errorf("%s: a placeholder survived", p.Slug)
		}
		if strings.Contains(string(html), "<!-- raw HTML omitted -->") {
			t.Errorf("%s: has raw HTML outside code, which isn't rendered", p.Slug)
		}
	}
}
