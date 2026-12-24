---
title: Working with an AI agent
summary: Connect Claude, Codex or another agent so it can build, deploy and debug your apps with you.
kind: tutorial
order: 3
---
# Working with an AI agent

You can build apps here without writing code yourself. An AI coding agent
(Claude Code, Codex, the Claude app, ...) writes the code and pushes it, and
the cluster's **MCP server** lets it see what's running, read logs, and look
things up in these docs.

## 1. Connect your agent

The MCP server is at `{{server}}/mcp`. The first time your agent uses it, a
browser window opens: sign in with your family account and click **Allow**.
After that the agent stays signed in (for 30 days after you last used it).

**Claude Code:**

```sh
claude mcp add --transport http family {{server}}/mcp
```

**Codex:**

```sh
codex mcp add family --url {{server}}/mcp
```

**The Claude app** (desktop or web): Settings → Connectors → Add custom
connector, with the URL `{{server}}/mcp`.

Other agents: anything that supports remote MCP servers with OAuth sign-in
works. `fam mcp` prints these commands again.

## 2. Give it a folder to work in

Coding agents work on files on your computer, so start in an app's folder:

```sh
fam new birthday-reminders     # a new app
# or
fam clone guestbook            # one you already have
cd birthday-reminders
claude                         # or codex, ...
```

Every app folder has an `AGENTS.md`: instructions that tell agents how apps
work here, so they don't have to guess.

On Windows, run the agent in the same place you installed `fam`: in
PowerShell if you chose Windows, inside WSL if you chose WSL. An agent in
one can't use `fam` and git set up in the other.

## 3. Ask for what you want

Describe the app the way you'd describe it to a person. For example:

> Make this a page where the family can add birthdays and see whose is
> coming up next. Only signed-in family members should see it. Deploy it
> and check that it's live.

A good agent will read the platform guide, write the code, update
`deploy/app.yaml`, commit, push, and then check `app_status` until the app
is live. If the deploy fails, it can read the job's output and the app's
logs, fix the problem, and push again.

Things that help:

- Say who should be able to use it ("anyone", "signed-in family",
  "only the household group").
- Say whether it needs to remember things. That means a volume.
- Ask it to explain what it changed, if you want to learn as you go.

## Ready-made prompts

The MCP server offers two starting points. In Claude Code they're slash
commands:

- `/mcp__family__new_app`: describe an idea; the agent plans the app, makes
  it, and deploys it.
- `/mcp__family__fix_app`: name an app that isn't working; the agent finds
  out why and fixes it.

Other agents show them under their MCP prompts menu, if they have one.

## What the agent can do

The MCP server's tools (see [MCP tools](mcp-tools) for details):

| Tool | What it's for |
|---|---|
| `platform_guide` | the short version of how everything works |
| `search_docs`, `read_doc`, `list_docs` | these docs |
| `whoami` | who you're signed in as, and your tenants |
| `list_apps` | your apps, and whether each is live |
| `app_status` | one app in detail: pods, restarts, recent events |
| `app_logs` | what an app printed |
| `restart_app` | restart an app without changing it |

The agent acts as you, and only on your own tenant's apps. It can't see
other people's apps, and it can't change what runs except by pushing to
your repositories, the same as you.

## When the agent gets stuck

- **It can't sign in to the MCP server.** Remove the server and add it
  again; a browser window should open. Signing in needs a family account
  that's allowed to use the cluster.
- **`git push` asks for a password.** Run `fam doctor`. Repositories cloned
  with `fam new` or `fam clone` use `fam` to sign git in, which needs you to
  be signed in (`fam login`).
- **It guesses how deploys work.** Ask it to read the platform guide first
  (`platform_guide`), or point it at a page here: "read the sign-in docs".
