---
title: Start here: your first app
summary: Install the fam tool, sign in, and put a web page on the internet in about ten minutes.
kind: tutorial
order: 1
---
# Start here: your first app

By the end of this page you'll have a web page of your own at
`https://hello-<tenant>.{{domain}}`, and you'll know the one thing that
matters most here: **pushing to `main` deploys**.

You need:

- A family account (the one you use for other family services). If signing
  in below says you aren't allowed, ask Bradley to add you.
- [git](https://git-scm.com/downloads) installed. You don't need to know it
  well: this page shows every command.
- A terminal: Terminal on a Mac, PowerShell or Windows Terminal on Windows,
  any shell on Linux.

Prefer to let an AI agent do the typing? Do steps 1 and 2, then read
[Working with an AI agent](agents).

## 1. Install fam

`fam` is a small tool for the things that are easier from your own
computer: signing in, getting your app's code, and checking on your apps.

On a Mac or Linux:

```sh
curl -fsSL {{server}}/install.sh | sh
```

It installs to `~/.local/bin/fam` and tells you if that folder isn't on your
`PATH` yet.

On Windows, open PowerShell (or Windows Terminal) and run:

```powershell
irm {{server}}/install.ps1 | iex
```

It asks where you'll use fam:

1. **Windows**: in PowerShell or Windows Terminal, with your usual Windows
   apps. The simplest choice, and what to pick if you're not sure.
2. **WSL**: in Linux running inside Windows. Some coding agents work best
   there. If WSL isn't set up yet, the installer sets it up: Windows asks
   for administrator permission, it may need a restart, and Ubuntu asks you
   to choose a Linux username and password. Then run the same command again
   and choose WSL once more.

If you choose WSL, do everything after this point (fam, git, your agent)
inside WSL: type `wsl` in a terminal, or open Ubuntu from the Start menu.

Check it worked:

```sh
fam version
```

## 2. Sign in

```sh
fam login
```

Your browser opens the family sign-in page. Once you're in, the terminal
says who you are. `fam whoami` shows it again, along with your **tenant**:
your own space on the cluster. Every app you make lives in it, and nobody
else's apps can reach it.

`fam doctor` checks everything is ready: git, the connection, your sign-in,
your tenant, and your access to Forgejo.

## 3. Make an app

```sh
fam new hello
```

This does four things:

1. Creates a private repository called `hello` in your tenant on
   [Forgejo]({{forgejo}}), the family's git server.
2. Fills it with a starter app: one web page and the files that tell the
   cluster how to run it.
3. Clones it into a new `hello` folder on your computer.
4. Pushes it, which deploys it.

## 4. Watch it deploy

Open the repository in Forgejo (`fam new` printed the link) and click
**Actions**. You'll see the deploy job working through its steps: build,
push, roll out, check. It takes about 15 seconds.

Or, from the terminal:

```sh
fam apps
```

When it says `live`, open `https://hello-<tenant>.{{domain}}` (with your
tenant's name). That's your page, on the internet.

## 5. Change it

Open `hello/site/index.html` in any text editor and change the words. Then:

```sh
cd hello
git commit -am "My first change"
git push
```

Wait about 15 seconds and reload the page. That's the whole loop: **edit,
commit, push**. There's no other way to change what runs, so whatever is on
`main` in Forgejo is always what's live.

## What's in the folder

```
Dockerfile                      how to build the app
site/index.html                 the page itself
deploy/app.yaml                 how to run it: port, sign-in, storage...
.forgejo/workflows/deploy.yml   the deploy job (leave it alone)
AGENTS.md                       instructions for AI coding agents
README.md
```

The starter app is a static web page, but an app can be written in any
language: the `Dockerfile` says how to build it. The next tutorial builds a
real one.

## Next

- [A guestbook with sign-in and saved data](guestbook): your first app with
  code, a database, and family sign-in.
- [Working with an AI agent](agents): let Claude or another agent write the
  code, deploy, and debug.
- [When something goes wrong](troubleshooting).
