"""Apply services.holyarrs.provision through HolyArrs' API (see holyarrs.nix).

holyarrs.service writes a fresh random API key to HOLYARRS_KEY_FILE before
every start (HOLYARRS_API_KEY_FILE), which replaces the one the previous
start made. This uses it, then deletes it -- in HolyArrs and on disk --
whether or not everything applied, so no key outlives a provisioning run.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ["HOLYARRS_URL"]
KEY_FILE = os.environ["HOLYARRS_KEY_FILE"]
# from_file paths name holyarrs.service's credentials; ours hold the same
# files under our own CREDENTIALS_DIRECTORY.
CREDS_FROM = os.environ.get("HOLYARRS_CREDS_FROM", "")
CREDS = os.environ.get("CREDENTIALS_DIRECTORY", "")
KEYS_DIR = os.environ["HOLYARRS_KEYS_DIR"]
KEY_LABEL = "Set by HOLYARRS_API_KEY_FILE"
# Declared keys carry this label prefix; keys made in the app don't, and
# are never touched.
DECLARED_PREFIX = "nixos: "
READY_TIMEOUT = 180


class ApiError(Exception):
    pass


def call(key, method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        BASE + path,
        data=data,
        method=method,
        headers={
            "X-Api-Key": key,
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:500]
        raise ApiError(f"{method} {path}: {e.code} {detail}") from None
    return json.loads(raw) if raw else None


def wait_ready(key):
    deadline = time.monotonic() + READY_TIMEOUT
    while True:
        try:
            return call(key, "GET", "/api/v1/auth/me")
        except (urllib.error.URLError, ConnectionError, ApiError) as e:
            if time.monotonic() > deadline:
                raise ApiError(f"HolyArrs did not answer in time: {e}")
            time.sleep(2)


def resolve(value):
    """Replace {"from_file": path} with the file's contents."""
    if isinstance(value, dict):
        if set(value) == {"from_file"}:
            path = value["from_file"]
            if CREDS_FROM and path.startswith(CREDS_FROM + "/"):
                path = CREDS + path[len(CREDS_FROM):]
            with open(path) as f:
                return f.read().rstrip("\n")
        return {k: resolve(v) for k, v in value.items()}
    if isinstance(value, list):
        return [resolve(v) for v in value]
    return value


def read_key_file(name):
    try:
        with open(os.path.join(KEYS_DIR, name)) as f:
            return f.read().strip()
    except FileNotFoundError:
        return ""


def write_key_file(name, value):
    path = os.path.join(KEYS_DIR, name)
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o400)
    with os.fdopen(fd, "w") as f:
        f.write(value)
    os.replace(tmp, path)


def sync_api_keys(key, wanted, attempt):
    """Declared keys: HolyArrs makes the value and shows it once, so it is
    kept in KEYS_DIR/<name>. A key is kept while its file still matches it
    (same last four characters, same scopes); otherwise it is made again.
    Declared keys no longer declared are removed with their files."""
    have = {
        k["label"][len(DECLARED_PREFIX):]: k
        for k in call(key, "GET", "/api/v1/auth/keys")["keys"]
        if k["label"].startswith(DECLARED_PREFIX)
    }
    for name, spec in wanted.items():
        scopes = sorted(spec["scopes"])
        cur = have.get(name)
        stored = read_key_file(name)
        if (
            cur
            and stored
            and cur["hint"].endswith(stored[-4:])
            and sorted(cur["scopes"]) == scopes
        ):
            continue

        def make(name=name, cur=cur, scopes=scopes):
            if cur:
                call(key, "DELETE", f"/api/v1/auth/keys/{cur['id']}")
            made = call(
                key,
                "POST",
                "/api/v1/auth/keys",
                {"label": DECLARED_PREFIX + name, "scopes": scopes},
            )
            write_key_file(name, made["key"])

        attempt(f"API key {name}", make)
    for name, cur in have.items():
        if name not in wanted:

            def drop(name=name, cur=cur):
                call(key, "DELETE", f"/api/v1/auth/keys/{cur['id']}")
                try:
                    os.remove(os.path.join(KEYS_DIR, name))
                except FileNotFoundError:
                    pass

            attempt(f"removal of API key {name}", drop)


def apply(key, cfg):
    failures = []

    def attempt(what, fn):
        try:
            fn()
            print(f"set {what}")
        except (ApiError, OSError) as e:
            print(f"FAILED {what}: {e}", file=sys.stderr)
            failures.append(what)

    sync_api_keys(key, cfg.get("apiKeys", {}), attempt)

    for path, body in cfg.get("put", {}).items():
        attempt(path, lambda p=path, b=body: call(key, "PUT", p, resolve(b)))

    people = cfg.get("people", {})
    limits = cfg.get("askLimits", {})
    if people or limits:
        users = call(key, "GET", "/api/v1/users")["users"]
        ids = {u["name"]: u["id"] for u in users}
        for kind, path, wanted in (
            ("person", "/api/v1/users/{}", people),
            ("ask limit", "/api/v1/ask-limits/{}", limits),
        ):
            for name, body in wanted.items():
                if name not in ids:
                    # People appear when they first sign in (single
                    # sign-on makes the account); the next start sets them.
                    print(f"skipped {kind} {name}: not a member yet")
                    continue
                attempt(
                    f"{kind} {name}",
                    lambda p=path.format(ids[name]), b=body: call(
                        key, "PUT", p, resolve(b)
                    ),
                )
    return failures


def drop_key(key):
    try:
        keys = call(key, "GET", "/api/v1/auth/keys")["keys"]
        for k in keys:
            if k["label"] == KEY_LABEL and k["hint"].endswith(key[-4:]):
                call(key, "DELETE", f"/api/v1/auth/keys/{k['id']}")
                print("removed the provisioning API key")
    except (ApiError, urllib.error.URLError) as e:
        # The next start replaces it anyway.
        print(f"could not remove the API key: {e}", file=sys.stderr)
    try:
        os.remove(KEY_FILE)
    except FileNotFoundError:
        pass


def main():
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    try:
        with open(KEY_FILE) as f:
            key = f.read().strip()
    except FileNotFoundError:
        sys.exit(
            f"{KEY_FILE} is gone: a run already used it. Restart "
            "holyarrs.service (which starts this again with a new key)."
        )
    try:
        wait_ready(key)
        failures = apply(key, cfg)
    finally:
        drop_key(key)
    if failures:
        sys.exit("not applied: " + ", ".join(failures))


if __name__ == "__main__":
    main()
