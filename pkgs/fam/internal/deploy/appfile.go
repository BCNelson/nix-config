package deploy

import (
	"fmt"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"sigs.k8s.io/yaml"
)

// AppFile is one deploy/<name>.app.yaml (or deploy/app.yaml, named after the
// repository). Everything except name, build and image is the FamilyApp's
// spec, passed through; the CRD validates it.
type AppFile struct {
	Name  string
	File  string
	Build *Build // nil when Image is a ready-made image
	Image string
	Spec  map[string]any
}

type Build struct {
	Context    string `json:"context"`    // directory, relative to the repository
	Dockerfile string `json:"dockerfile"` // relative to Context
}

var appName = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,28}[a-z0-9])?$`)

// LoadAppFiles reads every app file under repoDir/deploy.
func LoadAppFiles(repoDir, repoName string) ([]AppFile, error) {
	matches, _ := filepath.Glob(filepath.Join(repoDir, "deploy", "*.yaml"))
	sort.Strings(matches)
	var out []AppFile
	for _, m := range matches {
		base := filepath.Base(m)
		var name string
		switch {
		case base == "app.yaml":
			name = strings.ToLower(repoName)
		case strings.HasSuffix(base, ".app.yaml"):
			name = strings.TrimSuffix(base, ".app.yaml")
		default:
			continue // other yaml in deploy/ is not ours
		}
		raw, err := os.ReadFile(m)
		if err != nil {
			return nil, err
		}
		var doc map[string]any
		if err := yaml.Unmarshal(raw, &doc); err != nil {
			return nil, fmt.Errorf("deploy/%s: %w", base, err)
		}
		if doc == nil {
			doc = map[string]any{}
		}
		if n, ok := doc["name"].(string); ok && n != "" {
			name = n
		}
		delete(doc, "name")
		if !appName.MatchString(name) {
			return nil, fmt.Errorf("deploy/%s: app name %q must be lowercase letters, digits and dashes (at most 30)", base, name)
		}
		af := AppFile{Name: name, File: "deploy/" + base}
		if img, ok := doc["image"].(string); ok && img != "" {
			af.Image = img
			if _, both := doc["build"]; both {
				return nil, fmt.Errorf("%s: set build or image, not both", af.File)
			}
		} else {
			b := Build{Context: ".", Dockerfile: "Dockerfile"}
			if m, ok := doc["build"].(map[string]any); ok {
				if c, ok := m["context"].(string); ok && c != "" {
					b.Context = c
				}
				if d, ok := m["dockerfile"].(string); ok && d != "" {
					b.Dockerfile = d
				}
			}
			for _, p := range []string{b.Context, b.Dockerfile} {
				if c := path.Clean("/" + p); strings.Contains(p, "..") || c == "" {
					return nil, fmt.Errorf("%s: build paths must stay inside the repository", af.File)
				}
			}
			af.Build = &b
		}
		delete(doc, "build")
		delete(doc, "image")
		// `auth: required` is shorthand for `auth: {mode: required}`.
		if mode, ok := doc["auth"].(string); ok {
			doc["auth"] = map[string]any{"mode": mode}
		}
		af.Spec = doc
		out = append(out, af)
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no deploy/app.yaml (or deploy/<name>.app.yaml) in the repository")
	}
	seen := map[string]string{}
	for _, a := range out {
		if prev, dup := seen[a.Name]; dup {
			return nil, fmt.Errorf("%s and %s both define app %q", prev, a.File, a.Name)
		}
		seen[a.Name] = a.File
	}
	return out, nil
}
