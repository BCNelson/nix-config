---
title: App file reference
summary: Every setting in deploy/app.yaml, with defaults and limits.
kind: reference
order: 1
---
# App file reference

Each app is one file in the repository's `deploy/` folder:
`deploy/app.yaml` is the app named after the repository, and
`deploy/<name>.app.yaml` is the app `<name>`. Every setting is optional.

```yaml
port: 8080
auth: public
env:
  GREETING: hello
```

## Building and running

### build

How to build the app's image, when `image` isn't set.

```yaml
build:
  context: .              # the folder the build sees (default: the repository)
  dockerfile: Dockerfile  # relative to context (default: Dockerfile)
```

Both paths must stay inside the repository.

### image

Run a published image instead of building one:
`image: docker.io/library/redis:7`. Use the full name, with the registry.
Set `build` or `image`, not both.

### command, args

Override the image's entrypoint (`command`) and its arguments (`args`), as
lists: `command: [python3, -u, worker.py]`.

### name

The app's name, instead of the one the file name gives it. Lowercase
letters, digits and dashes, at most 30 characters.

### env

Environment variables, as `NAME: value`. Names are letters, digits and
underscores, not starting with a digit; at most 100 of them. `PORT` is set
by the platform. Values are in git, so **not for passwords or keys**.

## Serving

### port

The port the app listens on, also given to it as `$PORT`. Default `8080`.
Listen on `0.0.0.0`, not localhost.

### access

- `public` (default): the app has a web address.
- `private`: no web address; only your other apps reach it, by name. See
  [Connecting apps](connecting-apps).

### host

The app's web address, without `https://`. Default
`<app>-<tenant>.{{domain}}`. Anything else must be a name Bradley has added
to your tenant: see [Your own domain](domains).

### auth

Who may visit. See [Sign-in](sign-in).

```yaml
auth: public            # default: anyone, no sign-in
auth: optional          # anyone; signed-in visitors identified
auth: required          # sign-in needed
auth:
  mode: required
  groups: [household]           # only these groups (up to 32)
  publicPaths: [/webhooks]      # no sign-in under these prefixes (up to 32)
```

`groups` and `publicPaths` only apply with `mode: required`.

## Health

### healthPath

A path that answers with a 2xx or 3xx status when the app is ready.
Default `/`. Checked every second while the app starts (it has 2 minutes),
then every 10 seconds; after a minute of failures the app is restarted.

### healthCheck

- `http` (default): ask for `healthPath`.
- `tcp`: check that `port` accepts connections. For `access: private` apps
  that don't speak HTTP, like databases and caches. Don't set `healthPath`
  with it.

## Size

### replicas

How many copies run: `0` (paused) to `3`. Default `1`. An app with volumes
runs at most 1.

### resources

```yaml
resources:
  memory: 256Mi   # default; also the limit: above it the app is restarted
  cpu: 500m       # default; the most it may use (1000m = one CPU core)
```

They count against your tenant's budget (see [Limits](limits)).

### volumes

Storage that survives deploys. Up to 4. See [Storing data](data).

```yaml
volumes:
  - name: data    # lowercase letters, digits and dashes
    path: /data   # where the app sees it
    size: 1Gi
```

## Full example

```yaml
# deploy/app.yaml: a website with sign-in and a database file
port: 8080
auth:
  mode: required
  groups: [household]
  publicPaths: [/healthz]
healthPath: /healthz
env:
  TZ: America/Denver
resources:
  memory: 384Mi
volumes:
  - {name: data, path: /data, size: 2Gi}
```
