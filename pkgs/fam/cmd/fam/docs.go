package main

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
)

// cmdDocs reads the documentation from famd, so it always matches the
// platform that's running (not whichever fam version is installed).
//
//	fam docs                      the pages
//	fam docs <page> [section...]  a page, or one section of it
//	fam docs search <words...>    search
func cmdDocs(g globals, args []string) error {
	switch {
	case len(args) == 0:
		s, err := getText(g, "/docs.md")
		if err != nil {
			return err
		}
		fmt.Print(s)
		fmt.Printf("\n`fam docs <page>` reads one; `fam docs search <words>` searches. In a browser: %s/docs\n", g.server)
		return nil
	case args[0] == "search":
		q := strings.Join(args[1:], " ")
		if q == "" {
			return errors.New("usage: fam docs search <words>")
		}
		var r struct {
			Hits []struct {
				Slug, Page, Section, Anchor, Snippet string
			}
		}
		if err := api(g, "GET", "/docs/search.json?q="+url.QueryEscape(q), nil, &r); err != nil {
			return err
		}
		if len(r.Hits) == 0 {
			fmt.Printf("Nothing matches %q. `fam docs` lists the pages.\n", q)
			return nil
		}
		for _, h := range r.Hits {
			where := h.Slug
			title := h.Page
			if h.Section != "" {
				where += " " + h.Anchor
				title += ": " + h.Section
			}
			fmt.Printf("%s\n  fam docs %s\n  %s\n\n", title, where, h.Snippet)
		}
		return nil
	default:
		path := "/docs/" + url.PathEscape(strings.TrimSuffix(args[0], ".md")) + ".md"
		if len(args) > 1 {
			path += "?section=" + url.QueryEscape(strings.Join(args[1:], " "))
		}
		s, err := getText(g, path)
		if err != nil {
			return err
		}
		fmt.Print(s)
		return nil
	}
}

// getText GETs a famd page as text, signed in, and returns its body even for
// a 404 (famd's 404s say what exists instead).
func getText(g globals, path string) (string, error) {
	tok, err := token(g.server)
	if err != nil {
		return "", err
	}
	req, err := http.NewRequest("GET", g.server+path, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	switch {
	case resp.StatusCode == http.StatusUnauthorized:
		return "", errors.New("famd didn't accept your sign-in: run `fam login`")
	case resp.StatusCode == http.StatusNotFound:
		return "", errors.New(strings.TrimSpace(string(b)))
	case resp.StatusCode >= 300:
		return "", fmt.Errorf("%s: %s", resp.Status, strings.TrimSpace(string(b)))
	}
	return string(b), nil
}
