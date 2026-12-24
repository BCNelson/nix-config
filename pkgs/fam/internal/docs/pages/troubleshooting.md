---
title: When something goes wrong
summary: What failed deploys, crashing apps and common error messages mean, and how to fix them.
kind: guide
order: 6
---
# When something goes wrong

Start with two commands (or ask your agent, which has the same tools):

```sh
fam status <app>     # its state, its pods, why the last one ended, recent events
fam logs <app>       # what it printed
```

and, when the app runs but shows the wrong thing, what it has stored:
`fam data <app>` (see [Looking at your data](data#looking-at-your-data)).

and, for a failed deploy, the deploy job's log in Forgejo (the repository's
**Actions** tab).

## App states

`fam apps` and `fam status` show each app's state:

| State | Meaning |
|---|---|
| `live` | running and answering its health check |
| `RollingOut` | a new version is starting |
| `WaitingForIngress` | the new version is up; its address will answer in a moment |
| `RolloutFailed` | the new version didn't start; the message says why |
| `Invalid` | the app file asks for something that isn't allowed; the message says what |
| `Paused` | `replicas: 0` |

## The deploy job failed

Open the job's log in Forgejo. The step that failed says why:

- **Build failed.** The log shows the failing `Dockerfile` command's output:
  usually a typo, a missing file, or a package that failed to install. Fix
  it and push again. Try `docker build .` on your computer if you have
  Docker.
- **The app didn't become ready.** It built, but crashed or never answered
  its health check. The log shows its last lines; see below.
- **"exceeded quota"**: your tenant's apps together would use more CPU,
  memory, storage or pods than its budget. Make something smaller, pause
  an app you don't need (`replicas: 0`), or ask Bradley for more.
- **"already deployed from ..."**: another of your repositories already has
  an app with this name. Rename this one (`name:` in the app file).
- **"superseded"**: a newer push already deployed. Nothing to do.

## The app keeps restarting

`fam status <app>` says why the last copy ended:

- **"killed for running out of memory"** (`OOMKilled`): it used more than
  `resources.memory`. Raise it (`memory: 512Mi`), or find what's using so
  much.
- **`CrashLoopBackOff`** with an exit code: the program itself stopped,
  usually with an error. `fam logs <app> --previous` shows what the crashed
  copy printed before it died. The most common causes are a missing
  environment variable, a file it expected that isn't in the image, and an
  error on startup.
- **`ErrImagePull` / `ImagePullBackOff`**: the `image:` doesn't exist or is
  misspelled. Use the full name, like `docker.io/library/redis:7`.

## It works on my computer but not here

Check, in this order:

1. **It listens on `0.0.0.0`, not `localhost` or `127.0.0.1`.** Many
   frameworks default to localhost in development.
2. **It listens on `$PORT`** (8080 unless `port:` says otherwise).
3. **`healthPath` answers.** The platform asks for `/` (or your
   `healthPath`) every second while the app starts, and every 10 seconds
   after. It must answer with a 2xx or 3xx status within 2 minutes of
   starting, and keep answering. A page that needs sign-in still counts:
   the check comes from the platform, not through sign-in. An app that
   doesn't speak HTTP needs `healthCheck: tcp` (see
   [Connecting apps](connecting-apps)).
4. **It doesn't write files outside a volume and expect them to stay.**
   They're lost on every restart. See [Storing data](data).
5. **It doesn't need something only your computer has**: a file in your
   home folder, a program you installed by hand, a database on localhost.

## The page says "unavailable" or "Bad gateway"

- During a deploy of an app with a volume, for a few seconds: expected.
- Otherwise the app isn't running: `fam status <app>`.

## Sign-in problems

- **"Not a family app user"**: that account isn't allowed to use family
  apps. Ask Bradley.
- **"Not for you, sorry"**: the app is limited to some groups and that
  person isn't in them. See [Sign-in](sign-in#group-changes) if they were
  just added.
- **The app doesn't see who's signed in**: the app must have `auth:
  optional` or `auth: required`; with `auth: public` nobody is asked to sign
  in.

## Something is slow

- Each app has `resources.cpu` (default `500m`, half a CPU core) and
  `resources.memory` (default `256Mi`). Raise them in the app file, within
  your tenant's budget.
- Apps run inside a sandbox (gVisor) that makes some things slower, mainly
  heavy disk or network use. Most apps never notice.

## Still stuck

`fam restart <app>` restarts an app without changing anything, which
sometimes clears a stuck state. If nothing here helps, tell Bradley the app
name and what `fam status` says.
