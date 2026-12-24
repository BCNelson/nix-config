package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"

	"fam/internal/docs"
)

// Git asks `fam git-credential` for Forgejo passwords: a JWT famd mints for
// an hour, which Forgejo accepts through the person's Authorized
// Integration. No long-lived token ever sits on the computer.
type forgejoCred struct {
	Username string `json:"username"`
	Token    string `json:"token"`
}

func forgejoToken(g globals) (*forgejoCred, error) {
	var c forgejoCred
	if err := api(g, "POST", "/v1/forgejo-token", nil, &c); err != nil {
		return nil, err
	}
	return &c, nil
}

func cmdGitCredential(g globals, args []string) error {
	if len(args) == 0 || args[0] != "get" {
		return nil // store/erase: nothing to keep
	}
	in := map[string]string{}
	sc := bufio.NewScanner(os.Stdin)
	for sc.Scan() {
		k, v, ok := strings.Cut(sc.Text(), "=")
		if ok {
			in[k] = v
		}
	}
	var me meInfo
	if err := api(g, "GET", "/v1/me", nil, &me); err != nil {
		return err
	}
	fu, _ := url.Parse(me.Forgejo)
	if in["host"] != fu.Host {
		return nil // not ours: let git ask elsewhere
	}
	c, err := forgejoToken(g)
	if err != nil {
		return err
	}
	fmt.Printf("username=%s\npassword=%s\n", c.Username, c.Token)
	return nil
}

// helperConfig is the git config that makes git ask fam for credentials,
// for Forgejo only.
func helperConfig(g globals, forgejo string) ([]string, error) {
	self, err := os.Executable()
	if err != nil {
		return nil, err
	}
	self = filepath.ToSlash(self)
	h := fmt.Sprintf("!'%s' --server '%s' git-credential", self, g.server)
	key := "credential." + strings.TrimRight(forgejo, "/") + ".helper"
	// The empty value first clears helpers configured elsewhere for this
	// URL, so a stale stored password doesn't win.
	return []string{key, "", key, h}, nil
}

func git(dir string, args ...string) error {
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	return cmd.Run()
}

func pickTenant(g globals, me *meInfo) (string, error) {
	if g.tenant != "" {
		return g.tenant, nil
	}
	switch len(me.Tenants) {
	case 0:
		return "", errors.New("you aren't in a tenant yet: ask Bradley to add you")
	case 1:
		return me.Tenants[0], nil
	}
	return "", fmt.Errorf("you're in several tenants (%s): add --tenant", strings.Join(me.Tenants, ", "))
}

func cmdClone(g globals, args []string) error {
	name, rest, err := one(args, "repository")
	if err != nil {
		return err
	}
	var me meInfo
	if err := api(g, "GET", "/v1/me", nil, &me); err != nil {
		return err
	}
	t, err := pickTenant(g, &me)
	if err != nil {
		return err
	}
	dir := name
	if len(rest) > 0 {
		dir = rest[0]
	}
	return clone(g, &me, t, name, dir)
}

func clone(g globals, me *meInfo, tenant, name, dir string) error {
	cfg, err := helperConfig(g, me.Forgejo)
	if err != nil {
		return err
	}
	remote := fmt.Sprintf("%s/%s/%s.git", strings.TrimRight(me.Forgejo, "/"), tenant, name)
	args := []string{}
	for i := 0; i < len(cfg); i += 2 {
		args = append(args, "-c", cfg[i]+"="+cfg[i+1])
	}
	if err := git("", append(args, "clone", remote, dir)...); err != nil {
		return err
	}
	// Keep using fam for this repository's pushes and pulls.
	for i := 0; i < len(cfg); i += 2 {
		if err := git(dir, "config", "--add", cfg[i], cfg[i+1]); err != nil {
			return err
		}
	}
	return nil
}

var validName = regexp.MustCompile(`^[a-z]([a-z0-9-]{0,28}[a-z0-9])?$`)

// cmdNew creates the repository in the tenant's organization, fills it from
// the template, pushes it (which deploys it), and leaves a clone here.
func cmdNew(g globals, args []string) error {
	name, _, err := one(args, "name")
	if err != nil {
		return err
	}
	if !validName.MatchString(name) {
		return errors.New("names are lowercase letters, digits and dashes, start with a letter, at most 30 long")
	}
	if _, err := os.Stat(name); err == nil {
		return fmt.Errorf("./%s already exists", name)
	}
	var me meInfo
	if err := api(g, "GET", "/v1/me", nil, &me); err != nil {
		return err
	}
	t, err := pickTenant(g, &me)
	if err != nil {
		return err
	}
	c, err := forgejoToken(g)
	if err != nil {
		return err
	}
	body, _ := json.Marshal(map[string]any{"name": name, "private": true, "default_branch": "main",
		"description": "A family cluster app"})
	req, _ := http.NewRequest("POST", strings.TrimRight(me.Forgejo, "/")+"/api/v1/orgs/"+url.PathEscape(t)+"/repos", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+c.Token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode == http.StatusConflict {
		return fmt.Errorf("%s/%s already exists: `fam clone %s`", t, name, name)
	}
	if resp.StatusCode >= 300 {
		return fmt.Errorf("creating %s/%s in Forgejo: %s %s", t, name, resp.Status, strings.TrimSpace(string(b)))
	}
	fmt.Printf("Created %s/%s/%s\n", strings.TrimRight(me.Forgejo, "/"), t, name)

	if err := clone(g, &me, t, name, name); err != nil {
		return err
	}
	vars := docs.Vars{Server: g.server, Domain: me.AppsDomain, Forgejo: me.Forgejo}
	if err := writeTemplate(name, map[string]string{"{{.Name}}": name, "{{.Tenant}}": t, "{{.Domain}}": me.AppsDomain}, vars); err != nil {
		return err
	}
	for _, a := range [][]string{
		{"checkout", "-q", "-B", "main"},
		{"add", "-A"},
		{"-c", "user.name=" + me.User, "-c", "user.email=" + me.Email, "commit", "-q", "-m", "Start " + name + " from the family cluster template"},
		{"push", "-q", "-u", "origin", "main"},
	} {
		if err := git(name, a...); err != nil {
			return err
		}
	}
	fmt.Printf(`
%[1]s is deploying now (watch it under Actions in Forgejo).
It will be at https://%[1]s-%[2]s.%[3]s

  cd %[1]s
  # edit, then: git commit -am "..." && git push
  fam status %[1]s
`, name, t, me.AppsDomain)
	return nil
}

func writeTemplate(dir string, vars map[string]string, dv docs.Vars) error {
	repl := make([]string, 0, 2*len(vars))
	for k, v := range vars {
		repl = append(repl, k, v)
	}
	r := strings.NewReplacer(repl...)
	err := fs.WalkDir(docs.Template, "template", func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		rel := strings.TrimPrefix(p, "template/")
		b, err := docs.Template.ReadFile(p)
		if err != nil {
			return err
		}
		dst := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		return os.WriteFile(dst, []byte(r.Replace(string(b))), 0o644)
	})
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "AGENTS.md"), []byte(docs.Guide(dv)), 0o644)
}
