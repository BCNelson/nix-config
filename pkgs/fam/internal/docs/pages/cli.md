---
title: fam command reference
summary: Every fam command and option.
kind: reference
order: 3
---
# fam command reference

`fam` is for what's easier from your own computer: signing in, getting
repositories, and checking on apps. Deploying is `git push`. Install it
from [Start here](start#1-install-fam).

## Signing in

| Command | |
|---|---|
| `fam login` | sign in (opens your browser) |
| `fam logout` | sign out on this computer |
| `fam whoami` | who you are, your tenants and your groups |
| `fam doctor` | check that git, the connection, your sign-in, your tenant and Forgejo access all work |

## Repositories

| Command | |
|---|---|
| `fam new <name>` | create an app repository from the starter template in your tenant, clone it, and push it (which deploys it) |
| `fam clone <name>` | clone one of your tenant's repositories |

Both set git up to sign in through `fam`, so `git pull` and `git push` work
without a password while you're signed in.

## Apps

| Command | |
|---|---|
| `fam apps` (or `fam ls`) | every app in your tenant: state, commit, address |
| `fam status <app>` | one app: state, pods, why the last one ended, recent events |
| `fam logs <app>` | what it printed (200 lines per copy) |
| `fam logs <app> -n 1000` | more lines (up to 2000) |
| `fam logs <app> --previous` | what a crashed copy printed before it died |
| `fam logs <app> --since 10m` | only the last 10 minutes |
| `fam restart <app>` | restart it, with the same code and settings |

## Data

| Command | |
|---|---|
| `fam data <app>` | what the app has stored: SQLite files in its volumes, or its Postgres databases |
| `fam data <app> "<sql>"` | a read-only query of its live data (first 200 rows) |
| `fam data <app> .tables` | SQLite's tables (`.schema <table>` for one's columns) |
| `fam data <app> "\dt"` | Postgres's tables (`\d <table>` for one's columns) |
| `fam data <app> - < query.sql` | the query from a file |
| `--file`, `--db`, `--user` | which SQLite file, or which Postgres database and user |
| `--limit 2000`, `--format csv` or `json` | more rows, or output to save |

See [Looking at your data](data#looking-at-your-data).

## Help

| Command | |
|---|---|
| `fam docs` | list these documentation pages |
| `fam docs <page>` | read one, like `fam docs sign-in` |
| `fam docs <page> <section>` | read one section, like `fam docs sign-in group changes` |
| `fam docs search <words>` | search them |
| `fam mcp` | how to connect an AI agent |
| `fam version` | which version you have |

## Options

These work with every command, before or after it:

| Option | |
|---|---|
| `--tenant NAME` | which tenant, if you're in more than one |
| `--server URL` | another famd (default `$FAM_SERVER`, or `{{server}}`) |
