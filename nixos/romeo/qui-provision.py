"""Make qui's qBittorrent instances match the declared ones (nixarr.nix).

qui keeps instances in its database and only takes them through its API,
which needs a signed-in session. People sign in through authentik (OIDC,
which never touches qui's single local user), so the local user is ours:
each run sets it a fresh random password, signs in with it, applies the
instances (matched by name; added, or changed where they differ; others are
left alone), then sets another random password nobody keeps.
"""

import json
import os
import secrets
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request

QUI = os.environ["QUI_BIN"]
DIR = os.environ["QUI_DIR"]
URL = os.environ["QUI_URL"]
USER = "nixos-provision"
READY_TIMEOUT = 180


def run_qui(args, password):
    subprocess.run(
        [QUI, *args, "--config-dir", DIR, "--data-dir", DIR],
        input=password + "\n",
        text=True,
        check=True,
        capture_output=True,
    )


def local_user():
    db = sqlite3.connect(f"file:{DIR}/qui.db?mode=ro", uri=True)
    try:
        row = db.execute("SELECT username FROM user").fetchone()
    finally:
        db.close()
    return row[0] if row else None


def set_password():
    """A new random password for the local user (made if there is none)."""
    password = secrets.token_urlsafe(32)
    name = local_user()
    if name is None:
        run_qui(["create-user", "--username", USER], password)
        name = USER
    else:
        run_qui(["change-password", "--username", name], password)
    return name, password


class Api:
    # The session cookie by hand: with an https OIDC redirect URL qui marks it
    # Secure, and a cookie jar then never sends it back over plain http to
    # 127.0.0.1.
    def __init__(self):
        self.cookies = {}

    def call(self, method, path, body=None):
        req = urllib.request.Request(
            URL + path,
            data=None if body is None else json.dumps(body).encode(),
            method=method,
            headers={
                "Content-Type": "application/json",
                # qui's CSRF check
                "X-Requested-With": "XMLHttpRequest",
            },
        )
        if self.cookies:
            req.add_header(
                "Cookie", "; ".join(f"{k}={v}" for k, v in self.cookies.items())
            )
        try:
            # Adding or changing an instance waits on qui reaching it.
            with urllib.request.urlopen(req, timeout=180) as resp:
                for c in resp.headers.get_all("Set-Cookie") or []:
                    k, _, v = c.split(";", 1)[0].partition("=")
                    self.cookies[k.strip()] = v.strip()
                raw = resp.read()
        except urllib.error.HTTPError as e:
            detail = e.read().decode(errors="replace")[:300]
            raise RuntimeError(f"{method} {path}: {e.code} {detail}") from None
        except (urllib.error.URLError, TimeoutError) as e:
            raise RuntimeError(f"{method} {path}: {e}") from None
        return json.loads(raw) if raw else None


def wait_ready():
    deadline = time.monotonic() + READY_TIMEOUT
    while True:
        try:
            with urllib.request.urlopen(URL + "/health", timeout=10):
                return
        except (urllib.error.URLError, ConnectionError) as e:
            if time.monotonic() > deadline:
                sys.exit(f"qui did not answer in time: {e}")
            time.sleep(2)


def apply(api, wanted):
    have = {i["name"]: i for i in api.call("GET", "/api/instances")}
    failed = []
    for name, spec in wanted.items():
        body = {"name": name, **spec}
        cur = have.get(name)
        try:
            if cur is None:
                api.call("POST", "/api/instances", body)
                print(f"added instance {name}")
            elif any(cur.get(k) != v for k, v in spec.items()):
                api.call("PUT", f"/api/instances/{cur['id']}", body)
                print(f"changed instance {name}")
        except RuntimeError as e:
            print(f"FAILED instance {name}: {e}", file=sys.stderr)
            failed.append(name)
    return failed


def main():
    with open(sys.argv[1]) as f:
        wanted = json.load(f)
    wait_ready()
    name, password = set_password()
    try:
        api = Api()
        api.call("POST", "/api/auth/login", {"username": name, "password": password})
        failed = apply(api, wanted)
        api.call("POST", "/api/auth/logout")
    finally:
        set_password()
    if failed:
        sys.exit("not applied: " + ", ".join(failed))


if __name__ == "__main__":
    main()
