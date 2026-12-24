---
title: Your own domain
summary: Serve an app at a domain you own, like cwnel.com, instead of its .{{domain}} address.
kind: guide
order: 5
---
# Your own domain

Every public app gets `https://<app>-<tenant>.{{domain}}` automatically. If
you own a domain, an app can live there instead: `cwnel.com`, or
`recipes.cwnel.com`.

This needs Bradley for now: he lets your tenant use the domain and sets up
its certificate. You set up the domain's DNS.

## 1. Ask Bradley

Tell him the exact names you want, for example `cwnel.com` and
`recipes.cwnel.com`. He'll add them to your tenant and tell you where to
point them.

A name like `*.cwnel.com` (every subdomain) is possible too, but needs more
setup on both sides, so ask for the names you need.

## 2. Point the domain at the cluster

At the company you bought the domain from (its DNS settings page), add the
record Bradley gives you:

- For a subdomain like `recipes.cwnel.com`: a `CNAME` record.
- For the bare domain `cwnel.com`: an `A` record with an address, or, if
  your DNS company offers it, an `ALIAS`/`ANAME` record (sometimes called
  "CNAME flattening").

DNS changes can take from a few minutes to a few hours to reach everyone.

## 3. Use it in the app

In the app file:

```yaml
host: recipes.cwnel.com
```

Push, and the app moves to the new address. One app has one address; to
serve several names, ask Bradley about redirecting the others.

Sign-in works the same on your own domain: people sign in with their family
accounts, and your app gets the same `X-Fam-*` headers.

## If it doesn't work

- The deploy says **"ingress hosts must look like ... or be one of the
  tenant extra hosts"**: the name isn't added to your tenant yet, or is
  spelled differently. Check with Bradley.
- The browser can't find the site: DNS hasn't reached you yet, or the
  record is wrong. Check it with an online DNS lookup tool.
- The browser warns about the certificate: the certificate isn't set up
  yet. Tell Bradley.
