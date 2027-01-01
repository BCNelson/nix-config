package guard

import (
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
)

// Which files a search would open. Agents search this repo constantly and
// mostly exclude sensitive.nix themselves, so the guard has to tell "leaves it
// out" from "reads it": blocking the exclusion it recommends teaches agents
// nothing and costs a retry every session.

const sensitiveName = "sensitive.nix"

var braces = regexp.MustCompile(`\{[^}]*\}`)

func isGrep(name string) bool {
	return name == "grep" || name == "egrep" || name == "fgrep"
}

// filter is one include/exclude option, in command-line order.
type filter struct {
	glob    string
	exclude bool
}

// splitFilters separates the file-filter options of grep, rg and find from the
// other arguments. Filters are not files, so they never count as reads.
func splitFilters(name string, args []string) (rest []string, filters []filter) {
	add := func(opt, glob string) {
		switch opt {
		case "--include":
			filters = append(filters, filter{glob, false})
		case "--exclude":
			filters = append(filters, filter{glob, true})
		default: // rg
			g, neg := strings.CutPrefix(glob, "!")
			filters = append(filters, filter{g, neg})
		}
	}
	isOpt := func(o string) bool {
		if isGrep(name) {
			return o == "--include" || o == "--exclude"
		}
		return name == "rg" && (o == "-g" || o == "--glob" || o == "--iglob")
	}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			return append(rest, args[i:]...), filters
		}
		if name == "find" {
			if (a == "-not" || a == "!") && i+2 < len(args) {
				switch args[i+1] {
				case "-name", "-iname", "-path", "-ipath", "-wholename":
					filters = append(filters, filter{strings.TrimPrefix(args[i+2], "*/"), true})
					i += 2
					continue
				}
			}
			rest = append(rest, a)
			continue
		}
		if isOpt(a) && i+1 < len(args) {
			add(a, args[i+1])
			i++
			continue
		}
		if opt, val, ok := strings.Cut(a, "="); ok && strings.HasPrefix(a, "--") && isOpt(opt) {
			add(opt, val)
			continue
		}
		if name == "rg" && strings.HasPrefix(a, "-g") {
			add("-g", strings.TrimPrefix(a[2:], "="))
			continue
		}
		rest = append(rest, a)
	}
	return rest, filters
}

// excludesAll reports whether a glob matches sensitive.nix in every directory.
func (f filter) excludesAll() bool {
	g := strings.TrimPrefix(f.glob, "**/")
	ok, err := filepath.Match(g, sensitiveName)
	return err == nil && ok
}

// mayInclude reports whether an include glob could match some sensitive.nix.
// It errs towards yes.
func (f filter) mayInclude(c call) bool {
	g := braces.ReplaceAllString(f.glob, "*")
	if i := strings.LastIndexByte(g, '/'); i >= 0 {
		// pkgs/** can't reach a secret under nixos/.
		lit := g
		if m := strings.IndexAny(g, "*?["); m >= 0 {
			lit = g[:m]
		}
		if d := strings.LastIndexByte(lit, '/'); d > 0 && !coversSensitive(c.resolve(lit[:d])) {
			return false
		}
		g = g[i+1:]
	}
	ok, err := filepath.Match(g, sensitiveName)
	return err != nil || ok
}

// verdict applies the filters in order; the last match wins in both grep and
// rg. matched is false when none of them mentions sensitive.nix, and then
// included is what the tool does with a file no filter matches.
func verdict(c call, filters []filter) (included, matched bool) {
	included = true
	for i, f := range filters {
		if !f.exclude && (i == 0 || c.name() == "rg") && !matched {
			included = false // an include list leaves everything else out
		}
		switch {
		case f.exclude && f.excludesAll():
			included, matched = false, true
		case !f.exclude && f.mayInclude(c):
			included, matched = true, true
		}
	}
	return included, matched
}

// searchTargets picks the paths out of a search's positional words, dropping
// the pattern. Words that don't exist are taken for misparsed option values;
// with nothing left the search covers the current directory.
func searchTargets(c call, args, pos []string) []string {
	if !hasFlag(args, 'e', "regexp") && !hasFlag(args, 'f', "file") && len(pos) > 0 {
		pos = pos[1:]
	}
	var out []string
	for _, p := range pos {
		if _, err := os.Stat(c.resolve(p)); err == nil {
			out = append(out, p)
		}
	}
	if len(out) == 0 {
		return []string{"."}
	}
	return out
}

// gitGrepReads asks git itself which files the pathspecs select.
func gitGrepReads(c call, args []string) bool {
	var specs []string
	dashed := false
	for i, a := range args {
		if a == "--" {
			specs, dashed = args[i+1:], true
			break
		}
	}
	if !dashed {
		// Revisions can sit here too: keep only what is clearly a path.
		pos := positional(args, "efmABCO", []string{"max-depth", "threads", "max-count"})
		if !hasFlag(args, 'e') && !hasFlag(args, 'f') && len(pos) > 0 {
			pos = pos[1:]
		}
		for _, p := range pos {
			_, err := os.Stat(c.resolve(p))
			if err == nil || strings.HasPrefix(p, ":") || strings.ContainsAny(p, "*?[") {
				specs = append(specs, p)
			}
		}
	}
	dir := c.resolve(".")
	for i := 1; i+1 < len(c.args) && c.args[i] != "grep"; i++ {
		if c.args[i] == "-C" {
			dir = call{dir: dir}.resolve(c.args[i+1])
		}
	}
	for _, s := range specs {
		if strings.ContainsRune(s, '\x00') {
			specs = nil // built at run time: assume the whole tree
			break
		}
	}
	out, err := exec.Command("git", append([]string{"-C", dir, "ls-files", "-z", "--"}, specs...)...).Output()
	if err != nil {
		return coversSensitive(dir)
	}
	for _, f := range strings.Split(string(out), "\x00") {
		if isSensitivePath(f) {
			return true
		}
	}
	return false
}
