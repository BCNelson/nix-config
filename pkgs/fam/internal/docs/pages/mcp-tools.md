---
title: MCP tools reference
summary: The tools, prompts and resources the family cluster's MCP server gives AI agents.
kind: reference
order: 4
---
# MCP tools reference

The MCP server is at `{{server}}/mcp`. Agents sign in with OAuth: the first
time, a browser window asks you to sign in and allow the agent. See
[Working with an AI agent](agents) for setting it up.

Every tool acts as you, on your tenant's apps only. Tools that take a
`tenant` need it only if you're in more than one.

## Documentation

| Tool | Arguments | |
|---|---|---|
| `platform_guide` | | the short version of how apps work here; agents should read it before changing an app |
| `list_docs` | | every documentation page: name, title, summary |
| `read_doc` | `page`, optional `section` | one page, or one section of it, as Markdown |
| `search_docs` | `query` | the sections that best match, with a snippet each |

## Apps

| Tool | Arguments | |
|---|---|---|
| `whoami` | | who you're signed in as, your groups and tenants |
| `list_apps` | `tenant` | every app: address, state, why it isn't live, which commit runs |
| `app_status` | `app`, `tenant` | one app: state, pods, restarts, why the last one ended, recent events |
| `app_logs` | `app`, `tenant`, `tail`, `previous`, `sinceMinutes` | what the app printed; `previous: true` for a crashed copy |
| `restart_app` | `app`, `tenant` | restart its copies one at a time, with the same code and settings |

There's no tool to deploy: agents deploy by pushing to `main`, like you.

## Data

| Tool | Arguments | |
|---|---|---|
| `data_sources` | `app`, `tenant` | what the app has stored: SQLite files in its volumes, or its Postgres databases |
| `query_data` | `app`, `sql`, `tenant`, `file`, `database`, `user`, `limit` | a read-only query of the app's live data; rows back (first 200) |

Queries can't change data. See [Looking at your data](data#looking-at-your-data).

## Prompts

Ready-made starting points. Claude Code shows them as slash commands.

| Prompt | Arguments | |
|---|---|---|
| `new_app` | `idea` | plan, build and deploy a new app from a description |
| `fix_app` | `app` | find out why an app isn't working, and fix it |

## Resources

Every documentation page is also an MCP resource, `fam://docs/<page>`, and
the platform guide is `fam://docs/guide`, for agents that read resources.
