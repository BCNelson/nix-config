package docs

import (
	"regexp"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Hit is one section that matches a search.
type Hit struct {
	Slug    string  `json:"slug"`
	Page    string  `json:"page"`
	Section string  `json:"section,omitempty"`
	Anchor  string  `json:"anchor,omitempty"`
	Snippet string  `json:"snippet"`
	Score   float64 `json:"-"`
}

// Search ranks sections by how many of the query's words they contain, and
// how often, counting a word in a heading or page title for more. The pages
// are few and short, so a scan is fast enough and needs no index.
func Search(query string, limit int) []Hit {
	terms := words(query)
	if len(terms) == 0 {
		return nil
	}
	var hits []Hit
	for _, p := range pages {
		title := strings.ToLower(p.Title + " " + p.Summary)
		for _, s := range p.Sections() {
			body := strings.ToLower(s.Text)
			head := strings.ToLower(s.Heading)
			score, matched := 0.0, 0
			for _, t := range terms {
				n := strings.Count(body, t)
				if n == 0 {
					continue
				}
				matched++
				score += float64(min(n, 5))
				if strings.Contains(head, t) {
					score += 4
				}
				if strings.Contains(title, t) {
					score++
				}
			}
			if matched == 0 {
				continue
			}
			// Sections holding every word beat ones with many of one.
			score *= float64(matched*matched) / float64(len(terms)*len(terms))
			hits = append(hits, Hit{Slug: p.Slug, Page: p.Title, Section: s.Heading, Anchor: s.Anchor,
				Snippet: snippet(plain(s.Text), terms), Score: score})
		}
	}
	sort.SliceStable(hits, func(i, j int) bool { return hits[i].Score > hits[j].Score })
	// At most three sections of one page, so one long page doesn't crowd
	// out the rest.
	perPage := map[string]int{}
	out := hits[:0]
	for _, h := range hits {
		if perPage[h.Slug]++; perPage[h.Slug] <= 3 {
			out = append(out, h)
		}
	}
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}

var (
	mdLink   = regexp.MustCompile(`\[([^\]]*)\]\([^)]*\)`)
	mdMarkup = strings.NewReplacer("**", "", "`", "", "| ", "", " |", "")
)

// plain turns a section's Markdown into readable text for a snippet: no
// heading line, code fences, emphasis or link targets.
func plain(md string) string {
	var lines []string
	for i, l := range strings.Split(md, "\n") {
		t := strings.TrimSpace(l)
		if (i == 0 && strings.HasPrefix(t, "#")) || strings.HasPrefix(t, "```") || strings.HasPrefix(t, "|---") {
			continue
		}
		lines = append(lines, l)
	}
	return mdMarkup.Replace(mdLink.ReplaceAllString(strings.Join(lines, "\n"), "$1"))
}

var stop = map[string]bool{"a": true, "an": true, "the": true, "to": true, "of": true, "in": true, "on": true,
	"is": true, "it": true, "my": true, "i": true, "do": true, "how": true, "and": true, "or": true, "for": true,
	"can": true, "what": true, "with": true, "does": true, "be": true, "use": true, "app": true, "apps": true}

func words(q string) []string {
	var out []string
	seen := map[string]bool{}
	for _, w := range strings.FieldsFunc(strings.ToLower(q), func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsDigit(r) && r != '.' && r != '-' && r != '_' && r != '/'
	}) {
		w = strings.Trim(w, ".-_/")
		if len(w) < 2 || stop[w] || seen[w] {
			continue
		}
		seen[w] = true
		out = append(out, w)
	}
	if len(out) == 0 {
		// A query of only common words ("my app") still means something.
		for _, w := range strings.Fields(strings.ToLower(q)) {
			if len(w) > 1 {
				out = append(out, w)
			}
		}
	}
	return out
}

// snippet is the section's text around the first matching word, on one
// line.
func snippet(text string, terms []string) string {
	flat := strings.Join(strings.Fields(text), " ")
	low := strings.ToLower(flat)
	at := -1
	for _, t := range terms {
		if i := strings.Index(low, t); i >= 0 && (at < 0 || i < at) {
			at = i
		}
	}
	const width = 240
	if at < 0 || len(flat) <= width {
		return truncate(flat, width)
	}
	start := max(0, at-width/3)
	for start > 0 && (flat[start-1] != ' ' || !utf8.RuneStart(flat[start])) {
		start--
	}
	s := flat[start:]
	if start > 0 {
		s = "…" + s
	}
	return truncate(s, width)
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	cut := strings.LastIndex(s[:n], " ")
	if cut < n/2 {
		cut = n
		for cut > 0 && !utf8.RuneStart(s[cut]) {
			cut--
		}
	}
	return s[:cut] + "…"
}
