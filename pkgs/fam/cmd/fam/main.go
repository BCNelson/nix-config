// fam is the family cluster's command-line tool, for the things that are
// easier on your own computer: signing in, getting repositories (with git
// credentials that renew themselves), starting a new app, and a quick look
// at how apps are doing. Deploying is `git push`.
package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"strings"
)

var version = "dev"

const usage = `fam: the family cluster from your computer.

  fam login                 sign in (opens your browser)
  fam logout
  fam whoami                who you are, and your tenants

  fam new <name>            create an app repository from the template, and clone it
  fam clone <name>          clone one of your tenant's repositories
  fam apps                  your apps, and whether they're live
  fam status <app>          one app: pods, why it restarted, recent events
  fam logs <app> [-n 200] [--previous] [--since 10m]
  fam restart <app>         restart its pods (same code and settings)
  fam data <app> ["<sql>"]  what an app has stored, or a read-only query of it

  fam docs [page]           the documentation (fam docs search <words> to search)
  fam mcp                   how to connect an AI agent (Claude, Codex, ...)
  fam doctor                check that everything is set up

Options for every command:
  --server URL              famd (default $FAM_SERVER or https://fam.apps.nel.family)
  --tenant NAME             if you belong to more than one

Deploy by pushing to main. The deploy job's log, in Forgejo, shows each step.
`

type globals struct {
	server string
	tenant string
}

func main() {
	g := globals{server: envOr("FAM_SERVER", "https://fam.apps.nel.family")}
	args := os.Args[1:]
	// Global flags may come before or after the command.
	var rest []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		name, val, hasVal := strings.Cut(strings.TrimLeft(a, "-"), "=")
		if strings.HasPrefix(a, "--") && (name == "server" || name == "tenant") {
			if !hasVal {
				if i+1 >= len(args) {
					die(fmt.Errorf("%s needs a value", a))
				}
				i++
				val = args[i]
			}
			if name == "server" {
				g.server = val
			} else {
				g.tenant = val
			}
			continue
		}
		rest = append(rest, a)
	}
	g.server = strings.TrimRight(g.server, "/")
	if len(rest) == 0 {
		fmt.Print(usage)
		os.Exit(2)
	}
	cmd, rest := rest[0], rest[1:]
	var err error
	switch cmd {
	case "login":
		err = cmdLogin(g)
	case "logout":
		err = cmdLogout(g)
	case "whoami":
		err = cmdWhoami(g)
	case "new":
		err = cmdNew(g, rest)
	case "clone":
		err = cmdClone(g, rest)
	case "apps", "ls":
		err = cmdApps(g)
	case "status":
		err = cmdStatus(g, rest)
	case "logs":
		err = cmdLogs(g, rest)
	case "restart":
		err = cmdRestart(g, rest)
	case "data", "db":
		err = cmdData(g, rest)
	case "docs", "doc":
		err = cmdDocs(g, rest)
	case "mcp":
		err = cmdMCP(g)
	case "doctor":
		err = cmdDoctor(g)
	case "git-credential":
		err = cmdGitCredential(g, rest)
	case "version", "--version":
		fmt.Println("fam", version)
	case "help", "-h", "--help":
		fmt.Print(usage)
	default:
		err = fmt.Errorf("unknown command %q (fam help lists them)", cmd)
	}
	if err != nil {
		die(err)
	}
}

func die(err error) {
	var ex *exitError
	if errors.As(err, &ex) {
		os.Exit(ex.code)
	}
	fmt.Fprintln(os.Stderr, "fam:", err)
	os.Exit(1)
}

type exitError struct{ code int }

func (e *exitError) Error() string { return fmt.Sprintf("exit %d", e.code) }

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func one(args []string, what string) (string, []string, error) {
	if len(args) == 0 || strings.HasPrefix(args[0], "-") {
		return "", nil, fmt.Errorf("which %s?", what)
	}
	return args[0], args[1:], nil
}

func parse(fs *flag.FlagSet, args []string) error {
	fs.SetOutput(os.Stderr)
	return fs.Parse(args)
}
