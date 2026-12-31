---
title: How deploys work
summary: What happens when you push, several apps in one repository, ready-made images, pausing, undoing a deploy.
kind: guide
order: 1
---
# How deploys work

**Pushing to `main` deploys.** There's no deploy button and no other way to
change what runs, so whatever is on `main` in Forgejo is always what's live.
Other branches don't deploy: use them for work in progress.

## What happens when you push

The repository's deploy job (`.forgejo/workflows/deploy.yml`) runs on the
family runner and goes through these steps:

1. **Read** every app file in `deploy/`.
2. **Build** the `Dockerfile`. Builds are cached, so steps that haven't
   changed are reused. If you changed only files in `deploy/`, nothing is
   rebuilt.
3. **Roll out** the new version next to the old one.
4. **Check** that the new version answers its `healthPath`, then switch
   traffic over and stop the old one.

Deploys usually take 10 to 20 seconds; the first build of an app (or after
changing its base image) takes longer.

The job's log in Forgejo (the repository's **Actions** tab) shows each step.
If a deploy fails, the log says which step and why: a failed build shows the
failing command's output, and an app that crashes on start shows its last
log lines.

When a deploy fails, the old version keeps running, with one exception: an
app with a [volume](data) stops its old version before starting the new one
(only one copy may use a volume at a time), so if the new version doesn't
start, the app is down until you push a fix or [undo the
deploy](#undoing-a-deploy).

## Running tests

The family runner only deploys. For tests, builds and other checks, add a
workflow that runs on `family-ubuntu`, for example
`.forgejo/workflows/test.yml`:

```yml
on: [push]
jobs:
  test:
    runs-on: family-ubuntu
    steps:
      - uses: actions/checkout@v4
      - run: ./test.sh
```

It's an Ubuntu machine with internet access; name another image under
`container:` if you need one. `ubuntu-latest` doesn't work here: a job that
asks for it waits forever. Docker isn't available inside a job. Everyone
shares two jobs at a time and 6 GB of memory, and a job may take an hour at
most. A failing test doesn't stop the deploy, which is a separate workflow.

## Undoing a deploy

Push the old code back:

```sh
git revert HEAD
git push
```

This makes a new commit that undoes the last one, and deploys it. `fam apps`
shows which commit each app is running.

## Several apps in one repository

`deploy/app.yaml` is the app named after the repository. Any other
`deploy/<name>.app.yaml` file is another app called `<name>`, deployed by
the same push. Use this for parts that belong together, like a website and
a background worker, or a website and its database:

```
deploy/app.yaml          the website (named after the repository)
deploy/worker.app.yaml   a background worker, built from the same Dockerfile
deploy/db.app.yaml       a database, from a ready-made image
```

App names are lowercase letters, digits and dashes, at most 30 characters.
`name:` in an app file overrides the name the file would give it.

An app's address is `https://<app>-<tenant>.{{domain}}`, so names are
unique within your tenant, across all your repositories. An app belongs to
the repository that first deployed it: another repository with an app of
the same name gets "already deployed from ..." and must pick another name.

[Connecting apps](connecting-apps) shows how the parts talk to each other.

## Ready-made images

An app doesn't have to be built from your code. `image:` runs a published
container image instead:

```yaml
image: docker.io/library/redis:7
access: private
port: 6379
```

Use the full name, including the registry (`docker.io/library/...`,
`ghcr.io/...`).

## Building something else

By default the app is built from `Dockerfile` at the top of the repository.
To build from elsewhere, for example when two apps in one repository need
different builds:

```yaml
build:
  context: worker          # the folder the build sees
  dockerfile: Dockerfile   # relative to context
```

## Pausing and removing an app

`replicas: 0` stops an app without losing anything: its settings and data
stay, and setting `replicas: 1` brings it back.

Deleting an app's file from `deploy/` does **not** remove the app. That way
a mistake can't delete an app or its data. To remove an app for good, pause
it, and ask Bradley.

## Restarting

`fam restart <app>` (or the agent's `restart_app`) restarts an app with the
same code and settings. That's useful when it's stuck. It doesn't pick up
changes: those come only from a push.

## Settings and secrets

`env:` in an app file sets environment variables:

```yaml
env:
  GREETING: hello
  LOG_LEVEL: debug
```

These are in git for anyone who can read the repository, so **don't put
passwords or API keys there**. There's no place for secrets yet: if an app
needs one, ask Bradley.
