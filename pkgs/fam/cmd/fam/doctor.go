package main

import (
	"fmt"
	"net/http"
	"os/exec"
	"strings"
	"time"
)

// cmdDoctor checks each thing fam needs, in order, and says what to do
// about the first that's wrong.
func cmdDoctor(g globals) error {
	ok := true
	check := func(what string, err error, fix string) bool {
		if err == nil {
			fmt.Printf("  ok    %s\n", what)
			return true
		}
		ok = false
		fmt.Printf("  FAIL  %s: %v\n", what, err)
		if fix != "" {
			fmt.Printf("        %s\n", fix)
		}
		return false
	}
	fmt.Println("fam", version, "against", g.server)

	_, err := exec.LookPath("git")
	check("git is installed", err, "install git (https://git-scm.com/downloads)")

	c := &http.Client{Timeout: 10 * time.Second}
	resp, err := c.Get(g.server + "/healthz")
	if err == nil {
		resp.Body.Close()
		if resp.StatusCode != 200 {
			err = fmt.Errorf("%s", resp.Status)
		}
	}
	if !check("famd answers", err, "check your internet connection; if it persists, tell Bradley") {
		return &exitError{1}
	}

	var me meInfo
	err = api(g, "GET", "/v1/me", nil, &me)
	if !check("signed in", err, "run `fam login`") {
		return &exitError{1}
	}
	fmt.Printf("        as %s\n", me.User)
	if len(me.Tenants) == 0 {
		check("in a tenant", fmt.Errorf("not yet"), "ask Bradley to add you to one")
	} else {
		check("in a tenant ("+strings.Join(me.Tenants, ", ")+")", nil, "")
	}

	cred, err := forgejoToken(g)
	if err == nil {
		req, _ := http.NewRequest("GET", strings.TrimRight(me.Forgejo, "/")+"/api/v1/user", nil)
		req.Header.Set("Authorization", "Bearer "+cred.Token)
		var r *http.Response
		if r, err = c.Do(req); err == nil {
			r.Body.Close()
			if r.StatusCode != 200 {
				err = fmt.Errorf("Forgejo said %s", r.Status)
			}
		}
	}
	check("Forgejo accepts your credentials", err, "your account's Forgejo integration may be missing: tell Bradley")

	if !ok {
		return &exitError{1}
	}
	fmt.Println("All good.")
	return nil
}
