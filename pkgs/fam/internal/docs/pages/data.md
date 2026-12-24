---
title: Storing data
summary: Volumes that survive deploys, SQLite, running Postgres or Redis next to your app, and backups.
kind: guide
order: 3
---
# Storing data

An app's files are reset on every deploy and restart: anything it writes is
lost, except in a **volume**. A volume is a folder that stays, across
deploys, restarts, and even removing the app.

## Asking for a volume

```yaml
volumes:
  - name: data        # lowercase letters, digits and dashes
    path: /data       # where the app sees it
    size: 1Gi
```

- An app can have up to 4 volumes.
- `size` is how much it may hold: `500Mi`, `1Gi`, `20Gi`. All your tenant's
  volumes together share a storage budget (100Gi unless Bradley set another).
- The app sees an empty folder the first time, and whatever it left there
  every time after.

## What changes with a volume

Only one copy of an app may use its volume at a time. So:

- **Deploys stop the old version, then start the new one.** Expect a few
  seconds of "unavailable" during each deploy. Apps without volumes switch
  over with no gap.
- If the new version fails to start, the app stays down until you push a
  fix or undo the deploy (see [How deploys work](deploying#undoing-a-deploy)).
- It runs one copy at most: `replicas` can be 0 (paused) or 1. Two copies
  writing the same files, a SQLite database especially, would corrupt them.

## Removing a volume

Taking a volume out of the app file stops the app from using it but keeps
the data, in case it was a mistake. Putting the same `name` back brings the
data back. Removing an app keeps its volumes too. Kept volumes still count
against your storage budget; to delete one's data for good, ask Bradley.

## Backups

Volumes live on Bradley's server's main storage, which takes regular
snapshots and copies them to other machines. If you lose data (a bad deploy
deleted it, say), ask Bradley: he can usually bring a volume back as it was
a few hours or days ago.

## Looking at your data

To see what an app has actually stored, ask your agent (it has the
`data_sources` and `query_data` tools) or use `fam data`:

```sh
fam data guestbook                                 # what it stores
fam data guestbook .tables                         # SQLite: its tables
fam data guestbook "select * from entries order by id desc limit 10"
fam data db "\dt"                                  # Postgres: its tables
fam data db --db myapp "select count(*) from users"
```

For SQLite, name the app itself: it finds the database files in the app's
volumes (`--file` picks one if there are several). For Postgres, name the
database app (`db` in the example below).

It's read-only: a query can look at anything but change nothing, so it's
safe to let an agent explore. It reads the live data, not a copy, and a
long query is stopped after 30 seconds. Results show the first 200 rows
(`--limit` for up to 2000); `--format csv` or `--format json` gives
something to save or process.

It doesn't work for a Postgres that needs a password, or while the app has
no running copy (paused or crashing: see [When something goes wrong](troubleshooting)).
To change data, change the app's code, or write a small script the app
runs once.

## Which database?

**SQLite**, for most family apps. It's a file in your volume: no server to
run, nothing to connect to, and fast for anything a family will do. The
[guestbook tutorial](guestbook) uses it. Every common language can use it.

**Postgres**, if you need many apps sharing one database, or a framework
expects it. Run it as a second app in the same repository.

**Redis**, for caches and queues.

### Postgres next to your app

Add `deploy/db.app.yaml`:

```yaml
image: docker.io/library/postgres:17
access: private          # only your own apps can reach it
port: 5432
healthCheck: tcp         # Postgres doesn't speak HTTP
env:
  POSTGRES_HOST_AUTH_METHOD: trust
resources:
  memory: 512Mi
volumes:
  - name: data
    path: /var/lib/postgresql/data
    size: 5Gi
```

Your app connects to `postgres://postgres@db:5432/postgres`.

Keep the version in the image (`postgres:17`, not `postgres:latest`), and
don't change it to a new major version on your own: Postgres 18 can't open
a 17's data, and the app will fail to start. Minor updates (17.2 to 17.3)
are fine. To move to a new major version, ask Bradley.

`POSTGRES_HOST_AUTH_METHOD: trust` means no password. That's reasonable
here because `access: private` apps can only be reached by your own apps:
not the internet, not other family members' apps. If you'd still rather
have a password, ask Bradley about secrets; a password written in the app
file is visible to anyone who can read the repository.

### Redis next to your app

`deploy/cache.app.yaml`:

```yaml
image: docker.io/library/redis:7
access: private
port: 6379
healthCheck: tcp
```

Your app connects to `redis://cache:6379`. Add a volume at `/data` if what
Redis holds should survive restarts.

## Files people upload

Put them in a volume too, under a folder your app controls, and serve them
through your app. Keep the volume's `size` in mind: an app that lets people
upload photos can fill 1Gi quickly.
