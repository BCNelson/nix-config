---
title: Connecting apps
summary: How your apps reach each other, private apps, and what an app can and can't connect to.
kind: guide
order: 4
---
# Connecting apps

## Your apps reach each other by name

Every app in your tenant can reach every other one by its name:

- `http://<app>` (port 80) for an app that serves HTTP.
- `<app>:<port>` on the app's own `port` too, which is what databases and
  their client libraries expect: `db:5432`, `cache:6379`.

So a website called `shop` talks to its API called `shop-api` at
`http://shop-api`, wherever each one's code lives.

## Private apps

`access: private` gives an app no web address. Only your own apps can reach
it, by name. Use it for anything that isn't meant for visitors: databases,
caches, internal APIs, background workers.

```yaml
access: private
```

A private app that doesn't speak HTTP (a database, a cache, a plain TCP
service) needs `healthCheck: tcp`, so the platform checks that its port
accepts connections instead of asking it for a web page:

```yaml
image: docker.io/library/redis:7
access: private
port: 6379
healthCheck: tcp
```

## Background workers

A worker that only does jobs (sends reminders, processes uploads) still has
to answer the health check, because that's how the platform knows it
started properly. The simplest way is a tiny web server on `$PORT` in the
worker that answers `/` with "ok". Make the worker `access: private`.

## What your apps can connect to

- **The internet**: any website or API, on any port.
- **Your own apps**, as above.

And what they can't:

- Other family members' apps. Each tenant is sealed off from the others.
- Bradley's home network and the server the apps run on.

If two tenants' apps need to talk to each other, ask Bradley.

## Sign-in between your own apps

Requests by name go straight from one app to the other: they skip the
sign-in layer. So:

- A `required` app answers its neighbours without anyone signing in.
- The `X-Fam-User` headers on such a request are whatever the calling app
  sent, not set by the platform. That's fine between your own apps (they're
  all yours), but if one app acts on behalf of a visitor, have it pass the
  visitor along explicitly and have the other trust only that.
