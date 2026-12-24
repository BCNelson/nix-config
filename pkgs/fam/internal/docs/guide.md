# The family cluster: how apps work here

Apps run on romeo, Bradley's home server, each in its own sandbox. You own
your apps' code; the platform runs them. **Pushing to `main` deploys.**
There is no other way to change what runs, so the repository is always the
truth.

This is the short version. The full documentation is at {{server}}/docs;
agents with the family MCP server can `search_docs` and `read_doc` it, and
`fam docs` shows it in a terminal. Read the relevant page before guessing.

## A repository

```
Dockerfile              how to build the app (any language)
deploy/app.yaml         how to run it (below)
.forgejo/workflows/deploy.yml   the deploy job (leave it as `fam new` made it)
AGENTS.md               this guide, for coding agents
```

- Repositories live in your tenant's organization on {{forgejo}}.
  `fam new <name>` creates one from the template; `fam clone <name>` gets an
  existing one.
- `deploy/app.yaml` is the app named after the repository. A repository can
  hold more apps: `deploy/<name>.app.yaml` is the app `<name>` (a worker, a
  database). Names: lowercase letters, digits and dashes, at most 30, unique
  in the tenant.
- A push to `main` builds the Dockerfile, deploys every app file, and waits
  until each is live. The job's log shows every step; a failed build shows
  the failing step's output, a crashing app its last log lines.
- Deploys usually take 10–20 seconds. Changing only `deploy/` files reuses
  the image (no build).
- After pushing, check with `app_status` (MCP) or `fam status <app>` that the
  app is live before saying it's done.

## deploy/app.yaml

```yaml
port: 8080              # what the app listens on; also given as $PORT
env:                    # plain settings (not secrets: they're in git)
  GREETING: hello
auth: public            # public | optional | required (see "Sign-in")
replicas: 1             # 0 pauses the app; at most 3; at most 1 with volumes
healthPath: /           # answers 2xx/3xx when the app is ready
healthCheck: http       # or tcp: for private apps that don't speak HTTP
resources:
  memory: 256Mi         # also its limit: above it the app is restarted
  cpu: 500m
volumes:                # storage that survives deploys and restarts
  - {name: data, path: /data, size: 1Gi}
command: [...]          # optional: override the image's entrypoint
args: [...]             # optional
access: public          # public (default): has a URL. private: only reachable
                        # from your other apps, at http://<name> or <name>:<port>
image: docker.io/library/redis:7   # instead of building: run this image
build: {context: ., dockerfile: Dockerfile}   # the default
```

- The URL is `https://<app>-<tenant>.{{domain}}`. Other names (`host:`) need
  Bradley to add them to your tenant.
- Your apps reach each other by name: `http://<app>` (port 80), or
  `<app>:<port>` on the app's own port (`db:5432`).
- Listen on `0.0.0.0:$PORT`. The app must start answering `healthPath` within
  2 minutes of starting, and keep answering it.
- An app with volumes is replaced (stopped, then started) on each deploy
  rather than overlapped, since only one copy may use a volume. Others
  switch over with no downtime.
- SQLite in a volume is the simplest database. For Postgres or Redis, add a
  `deploy/db.app.yaml` with `image:`, `access: private`, `healthCheck: tcp`
  (`read_doc data` has working examples).
- Logs: write to stdout/stderr.
- Removing an app file doesn't delete the app; `replicas: 0` pauses it.

## Sign-in

The platform signs visitors in with the family's Authentik accounts; the app
writes no login code and holds no secrets.

```yaml
auth: public            # anyone; no sign-in (default)
auth: optional          # anyone; signed-in visitors are identified
auth:
  mode: required        # sign-in needed for every page...
  groups: [household]   # ...optionally only for these Authentik groups
  publicPaths: [/webhooks, /healthz]   # ...except under these paths
```

Each request then carries who is visiting, set by the platform (anything a
visitor sends in these headers is removed first, so the app can trust them):

```
X-Fam-User: alex                     (empty when nobody is signed in)
X-Fam-Email: alex@example.com
X-Fam-Name: Alex Nelson
X-Fam-Groups: household,fam-users    (comma-separated)
```

Link to `/.fam/login?rd=/where/to/return` for a sign-in button (useful with
`optional`) and `/.fam/logout` to sign out (of every family app; it ends on a
"signed out" page). A request without a session to a
`required` app gets a redirect to sign in (browsers) or a 401 (scripts).
Requests between your own apps by name don't pass through sign-in.

## Limits

- What an app can reach: the internet, and your own apps. Not Bradley's
  network, not other tenants' apps, not romeo itself.
- Builds can reach the internet (package downloads), nothing else.
- Each tenant has a CPU, memory, storage and pod budget; a deploy that
  doesn't fit fails with "exceeded quota".
- Apps run under gVisor (a sandboxed kernel). Almost everything works;
  exotic system calls may not.
- There's no place for secrets yet: never commit passwords or API keys.
  Ask Bradley if an app needs one.

## When something is wrong

- **The deploy job failed.** Its log says at which step and why.
- **The app is down or restarting.** `app_status` (MCP) or `fam status <app>`
  shows its pods, why the last one ended, and recent events. `app_logs` /
  `fam logs <app>` shows its output; `previous: true` / `--previous` shows
  what a crashed container printed before dying.
- **It runs but shows the wrong thing.** Look at what it stored:
  `data_sources` then `query_data` (MCP), or `fam data <app> "<sql>"`.
  Read-only, on live family data: show the person only what's needed.
- **OOMKilled** means it used more than `resources.memory`.
- **It works locally but not here**: check it listens on `0.0.0.0:$PORT` (not
  localhost) and that `healthPath` answers.
- `restart_app` / `fam restart <app>` restarts it without changing anything.
- More: `read_doc troubleshooting`.
