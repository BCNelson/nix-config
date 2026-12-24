---
title: A guestbook with sign-in and saved data
summary: Build a small Python app that knows who's visiting and keeps what they write, across deploys.
kind: tutorial
order: 2
---
# A guestbook with sign-in and saved data

This tutorial builds a guestbook: family members sign in, leave a note, and
the notes are still there after every deploy. Along the way you'll use the
three things most apps need:

- **Code** in a real language (Python here; any language works).
- **Sign-in** with family accounts, without writing any login code.
- **Storage** that survives deploys and restarts.

It assumes you've done [Start here](start), so `fam` is installed and you're
signed in.

## 1. Start the app

```sh
fam new guestbook
cd guestbook
```

You can delete `site/`: this app doesn't use it.

## 2. Write the code

Create `app.py`:

```python
import html
import os
import sqlite3
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs

# /data is the volume deploy/app.yaml asks for: it survives deploys.
db = sqlite3.connect(os.environ.get("DB", "/data/guestbook.db"))
db.execute("create table if not exists notes (who text, said text, at text default current_timestamp)")


class Guestbook(BaseHTTPRequestHandler):
    def do_GET(self):
        # The platform sets X-Fam-User when someone is signed in (and strips
        # it from anything a visitor sends), so the app can trust it.
        who = self.headers.get("X-Fam-User", "")
        notes = db.execute("select who, said, at from notes order by at desc limit 50").fetchall()
        if who:
            top = f"""<p>Hi {html.escape(self.headers.get("X-Fam-Name") or who)}!
              <a href="/.fam/logout">Sign out</a></p>
              <form method=post><input name=said maxlength=500 required autofocus>
              <button>Sign the guestbook</button></form>"""
        else:
            top = '<p><a href="/.fam/login?rd=/">Sign in</a> to sign the guestbook.</p>'
        items = "".join(
            f"<li><b>{html.escape(w)}</b>: {html.escape(s)} <small>{at}</small></li>" for w, s, at in notes
        )
        self.reply(200, f"<!doctype html><title>Guestbook</title><h1>Guestbook</h1>{top}<ul>{items}</ul>")

    def do_POST(self):
        who = self.headers.get("X-Fam-User", "")
        if not who:
            return self.reply(403, "Sign in first.")
        length = int(self.headers.get("Content-Length") or 0)
        said = parse_qs(self.rfile.read(length).decode()).get("said", [""])[0].strip()[:500]
        if said:
            db.execute("insert into notes (who, said) values (?, ?)", (who, said))
            db.commit()
        self.send_response(303)
        self.send_header("Location", "/")
        self.end_headers()

    def reply(self, code, body):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


print("guestbook listening on port", os.environ.get("PORT", "8080"), flush=True)
HTTPServer(("0.0.0.0", int(os.environ.get("PORT", "8080"))), Guestbook).serve_forever()
```

Three details matter on the cluster:

- It listens on `0.0.0.0` and the port in `$PORT`. An app that listens on
  `localhost` works on your computer but can't be reached here.
- It never asks for a password. The platform signs visitors in and tells the
  app who they are in the `X-Fam-User` header (and `X-Fam-Name`,
  `X-Fam-Email`, `X-Fam-Groups`).
- The database file is under `/data`, the volume. Anything written anywhere
  else is lost on the next deploy.

## 3. Say how to build it

Replace the `Dockerfile` with:

```dockerfile
FROM docker.io/library/python:3.13-slim
COPY app.py /app.py
CMD ["python3", "-u", "/app.py"]
```

`-u` makes Python print logs straight away, so `fam logs` shows them.

## 4. Say how to run it

Replace `deploy/app.yaml` with:

```yaml
port: 8080
auth: optional
volumes:
  - name: data
    path: /data
    size: 1Gi
```

- `auth: optional` lets anyone read the guestbook, and tells the app who's
  signed in. `auth: required` would make everyone sign in first; see
  [Sign-in](sign-in) for that and for limiting an app to certain people.
- `volumes` asks for 1 GiB of storage at `/data`. See
  [Storing data](data).

## 5. Deploy it

```sh
git add -A
git commit -m "A guestbook"
git push
```

Watch the job under **Actions** in Forgejo, or run `fam apps`. The first
build downloads Python, so it takes a little longer than later ones.

Open `https://guestbook-<tenant>.{{domain}}`, sign in, and leave a note.

## 6. Prove the data survives

Change the `<h1>` text in `app.py`, commit, and push again. When the new
version is live, your note is still there: the volume moved to the new
version of the app.

Deploying an app with a volume briefly stops the old version before starting
the new one, because only one copy may use the volume at a time. Expect a
few seconds of "unavailable" during a deploy. Apps without volumes switch
over with no gap.

## 7. Look inside

```sh
fam status guestbook     # is it running, has it restarted, why
fam logs guestbook       # what it printed, including each request
```

Try breaking it on purpose: add a typo to `app.py`, push, and see what
`fam status` and `fam logs --previous` tell you. Then fix it and push again.
[When something goes wrong](troubleshooting) walks through what each message
means.

## Where to go next

- [Sign-in](sign-in): require sign-in, or let in only some people.
- [Storing data](data): bigger databases, Postgres or Redis next to your app.
- [Working with an AI agent](agents): have an agent build the next one.
