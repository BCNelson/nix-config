---
title: Sign-in
summary: Let family members sign in to your app with their family accounts, limit an app to some people, and know who's visiting.
kind: guide
order: 2
---
# Sign-in

The platform signs visitors in with their family accounts (the same ones
used for other family services). Your app writes no login code, stores no
passwords, and holds no secrets: it reads who's visiting from a few request
headers.

## Choosing who gets in

Set `auth` in the app file:

```yaml
auth: public      # anyone; nobody is asked to sign in (the default)
```

```yaml
auth: optional    # anyone; people who have signed in are identified
```

```yaml
auth: required    # every page needs a signed-in family member
```

`required` takes two more settings:

```yaml
auth:
  mode: required
  groups: [household]             # only members of one of these groups
  publicPaths: [/webhooks, /api/status]  # no sign-in needed under these
```

- **groups** are groups in the family's account system (Authentik). Someone
  signed in but in none of them sees "Not for you, sorry". Ask Bradley which
  groups exist, or to make a new one.
- **publicPaths** are path prefixes that skip sign-in, for things like
  webhooks from other services or a status page. `/webhooks` covers
  `/webhooks` and everything under `/webhooks/`. Signed-in visitors are
  still identified there.

Only family accounts allowed to use family apps can sign in at all; anyone
else sees "Not a family app user".

## Knowing who's visiting

Every request to your app carries these headers:

| Header | Example | |
|---|---|---|
| `X-Fam-User` | `alex` | their username; empty when nobody is signed in |
| `X-Fam-Email` | `alex@example.com` | |
| `X-Fam-Name` | `Alex Nelson` | |
| `X-Fam-Groups` | `household,fam-users` | every group they're in, comma-separated |

The platform removes these headers from anything a visitor sends and sets
them itself, so your app can trust them. They're set (empty) even on public
apps, so code that reads them works everywhere.

Use `X-Fam-User` as the key for anything you store per person: it stays
the same when someone's name or email changes.

Python (standard library):

```python
user = self.headers.get("X-Fam-User", "")
groups = [g for g in self.headers.get("X-Fam-Groups", "").split(",") if g]
```

Node (Express):

```js
const user = req.get("X-Fam-User") || "";
const groups = (req.get("X-Fam-Groups") || "").split(",").filter(Boolean);
```

Go:

```go
user := r.Header.Get("X-Fam-User")
groups := strings.FieldsFunc(r.Header.Get("X-Fam-Groups"), func(c rune) bool { return c == ',' })
```

## Sign-in and sign-out links

Every app has two built-in pages:

- `/.fam/login?rd=/where/to/go/after` signs the visitor in and sends them
  back to `rd` (a path in your app). Use it for a "Sign in" button on an
  `optional` app.
- `/.fam/logout` signs them out of every family app and shows a "signed
  out" page.

```html
<a href="/.fam/login?rd=/">Sign in</a>
<a href="/.fam/logout">Sign out</a>
```

## What visitors see

- On a `required` app, someone who isn't signed in is sent to the family
  sign-in page, and comes back to the page they asked for.
- Scripts and API calls (requests that don't ask for a web page) get a
  `401` with `{"error": "sign-in required"}` instead of a redirect, so a
  program gets a clear answer rather than an HTML login form.
- A sign-in lasts 12 hours per app, and the family sign-in itself lasts a
  week, so people rarely see the sign-in page twice.

## Group changes

Groups are read when someone signs in. If Bradley adds someone to a group,
they'll see it in your app after they next sign in. Signing out
(`/.fam/logout`) and back in picks it up straight away.

## Testing locally

On your own computer nothing sets the headers, so set them yourself:

```sh
curl -H 'X-Fam-User: alex' -H 'X-Fam-Groups: household' http://localhost:8080/
```

(In Windows PowerShell, type `curl.exe`: plain `curl` there is a different
command.)

Or make the app fall back to a test user when it isn't running on the
cluster, for example when an environment variable you only set locally is
present.
