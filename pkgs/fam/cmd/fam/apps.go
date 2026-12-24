package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"text/tabwriter"
)

type meInfo struct {
	User       string   `json:"user"`
	Email      string   `json:"email"`
	Groups     []string `json:"groups"`
	Tenants    []string `json:"tenants"`
	Forgejo    string   `json:"forgejo"`
	AppsDomain string   `json:"appsDomain"`
}

type app struct {
	Name    string `json:"name"`
	URL     string `json:"url"`
	Ready   bool   `json:"ready"`
	Reason  string `json:"reason"`
	Message string `json:"message"`
	GitSHA  string `json:"gitSha"`
	Auth    string `json:"auth"`
	LiveAt  string `json:"liveAt"`
}

type appDetail struct {
	app
	Pods []struct {
		Name      string `json:"name"`
		Phase     string `json:"phase"`
		Ready     bool   `json:"ready"`
		Restarts  int32  `json:"restarts"`
		LastState string `json:"lastState"`
		Waiting   string `json:"waiting"`
	} `json:"pods"`
	Events []struct {
		Time, Type, Object, Reason, Message string
	} `json:"events"`
}

// api calls famd as the signed-in person.
func api(g globals, method, path string, body any, out any) error {
	tok, err := token(g.server)
	if err != nil {
		return err
	}
	u, _ := url.Parse(g.server + path)
	if g.tenant != "" {
		q := u.Query()
		q.Set("tenant", g.tenant)
		u.RawQuery = q.Encode()
	}
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, u.String(), rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 32<<20))
	if resp.StatusCode == http.StatusUnauthorized {
		return errors.New("famd didn't accept your sign-in: run `fam login`")
	}
	if resp.StatusCode >= 300 {
		var e struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(b, &e) == nil && e.Error != "" {
			return errors.New(e.Error)
		}
		return fmt.Errorf("%s: %s", resp.Status, strings.TrimSpace(string(b)))
	}
	if out != nil {
		return json.Unmarshal(b, out)
	}
	return nil
}

func cmdWhoami(g globals) error {
	var me meInfo
	if err := api(g, "GET", "/v1/me", nil, &me); err != nil {
		return err
	}
	fmt.Printf("%s <%s>\n", me.User, me.Email)
	fmt.Printf("tenants: %s\n", orNone(me.Tenants))
	fmt.Printf("groups:  %s\n", orNone(me.Groups))
	return nil
}

func orNone(s []string) string {
	if len(s) == 0 {
		return "(none)"
	}
	return strings.Join(s, ", ")
}

func cmdApps(g globals) error {
	var r struct {
		Tenant string `json:"tenant"`
		Apps   []app  `json:"apps"`
	}
	if err := api(g, "GET", "/v1/apps", nil, &r); err != nil {
		return err
	}
	if len(r.Apps) == 0 {
		fmt.Printf("No apps in %s yet. `fam new <name>` starts one.\n", r.Tenant)
		return nil
	}
	tw := tabwriter.NewWriter(os.Stdout, 0, 4, 2, ' ', 0)
	fmt.Fprintln(tw, "APP\tSTATE\tCOMMIT\tURL")
	for _, a := range r.Apps {
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\n", a.Name, state(a), short(a.GitSHA), a.URL)
	}
	return tw.Flush()
}

func state(a app) string {
	if a.Ready {
		return "live"
	}
	if a.Reason == "" {
		return "pending"
	}
	return a.Reason
}

func short(sha string) string {
	if len(sha) > 8 {
		return sha[:8]
	}
	return sha
}

func cmdStatus(g globals, args []string) error {
	name, _, err := one(args, "app")
	if err != nil {
		return err
	}
	var d appDetail
	if err := api(g, "GET", "/v1/apps/"+url.PathEscape(name), nil, &d); err != nil {
		return err
	}
	fmt.Printf("%s: %s", d.Name, state(d.app))
	if d.Message != "" {
		fmt.Printf(" (%s)", d.Message)
	}
	fmt.Println()
	if d.URL != "" {
		fmt.Printf("  url:    %s  (sign-in: %s)\n", d.URL, d.Auth)
	}
	if d.GitSHA != "" {
		fmt.Printf("  commit: %s, live since %s\n", d.GitSHA, d.LiveAt)
	}
	fmt.Println("\npods:")
	if len(d.Pods) == 0 {
		fmt.Println("  (none)")
	}
	for _, p := range d.Pods {
		ready := "not ready"
		if p.Ready {
			ready = "ready"
		}
		fmt.Printf("  %s  %s, %s, %d restarts\n", p.Name, p.Phase, ready, p.Restarts)
		if p.Waiting != "" {
			fmt.Printf("      waiting: %s\n", p.Waiting)
		}
		if p.LastState != "" {
			fmt.Printf("      last ended: %s  (fam logs %s --previous)\n", p.LastState, d.Name)
		}
	}
	if len(d.Events) > 0 {
		fmt.Println("\nrecent events:")
		for _, e := range d.Events {
			fmt.Printf("  %s  %-8s %s: %s\n", e.Time, e.Type, e.Reason, e.Message)
		}
	}
	return nil
}

func cmdLogs(g globals, args []string) error {
	name, rest, err := one(args, "app")
	if err != nil {
		return err
	}
	fs := flag.NewFlagSet("logs", flag.ContinueOnError)
	n := fs.Int("n", 200, "lines per pod")
	prev := fs.Bool("previous", false, "the previous (crashed) container's output")
	since := fs.String("since", "", "only the last duration, e.g. 10m")
	if err := parse(fs, rest); err != nil {
		return err
	}
	q := url.Values{"tail": {fmt.Sprint(*n)}}
	if *prev {
		q.Set("previous", "true")
	}
	if *since != "" {
		q.Set("since", *since)
	}
	var r struct {
		Pods []struct{ Pod, Log, Note string } `json:"pods"`
	}
	if err := api(g, "GET", "/v1/apps/"+url.PathEscape(name)+"/logs?"+q.Encode(), nil, &r); err != nil {
		return err
	}
	for _, p := range r.Pods {
		if len(r.Pods) > 1 {
			fmt.Printf("==> %s <==\n", p.Pod)
		}
		if p.Note != "" {
			fmt.Printf("(%s)\n", p.Note)
		}
		fmt.Print(p.Log)
	}
	return nil
}

func cmdRestart(g globals, args []string) error {
	name, _, err := one(args, "app")
	if err != nil {
		return err
	}
	if err := api(g, "POST", "/v1/apps/"+url.PathEscape(name)+"/restart", nil, nil); err != nil {
		return err
	}
	fmt.Printf("Restarting %s. `fam status %s` shows the new pods coming up.\n", name, name)
	return nil
}

func cmdMCP(g globals) error {
	fmt.Printf(`The family cluster's MCP server is %[1]s/mcp
Your agent signs you in itself (a browser window opens the first time).

  Claude Code:  claude mcp add --transport http family %[1]s/mcp
  Codex:        codex mcp add family --url %[1]s/mcp
  Claude app:   Settings > Connectors > Add custom connector, URL %[1]s/mcp

Each app repository's AGENTS.md tells agents how apps work here.
`, g.server)
	return nil
}
