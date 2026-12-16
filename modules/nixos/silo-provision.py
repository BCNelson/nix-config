"""Make Silo match what services.silo.provision declares (silo.nix).

Silo keeps libraries and most settings in its database and takes them only
through its admin API, with no API key that a file can supply. So the first
account is ours: on a fresh install this sets Silo up with a local owner
whose random password lives in a 0600 file under the state directory, and
every run signs in with it. People sign in through authentik and are admins
by group, so nobody needs this account by hand.

Each run: settings are written where they differ; libraries are matched by
name, added when missing and changed where a declared field differs.
Libraries that are not declared are left alone.
"""

import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.request

URL = os.environ["SILO_URL"]
PASSWORD_FILE = os.environ["SILO_PROVISION_PASSWORD_FILE"]
READY_TIMEOUT = 300


def call(method, path, body=None, token=None, if_match=None, etag=None):
    req = urllib.request.Request(
        URL + path,
        data=None if body is None else json.dumps(body).encode(),
        method=method,
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if if_match:
        req.add_header("If-Match", if_match)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read()
            if etag is not None:
                etag.append(resp.headers.get("ETag"))
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:400]
        raise RuntimeError(f"{method} {path}: {e.code} {detail}") from None
    except (urllib.error.URLError, TimeoutError) as e:
        raise RuntimeError(f"{method} {path}: {e}") from None
    return json.loads(raw) if raw else None


def setup_status():
    deadline = time.monotonic() + READY_TIMEOUT
    while True:
        try:
            return call("GET", "/api/v2/system/setup")
        except RuntimeError as e:
            if time.monotonic() > deadline:
                sys.exit(f"Silo did not answer in time: {e}")
            time.sleep(3)


def write_password(password):
    tmp = PASSWORD_FILE + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(password)
    os.replace(tmp, PASSWORD_FILE)


def sign_in(spec):
    status = setup_status()
    if status["needs_setup"]:
        password = secrets.token_urlsafe(32)
        # Saved before the account exists: a run that dies after setup
        # still leaves the password behind for the next one.
        write_password(password)
        pair = call(
            "POST",
            "/api/v2/auth/setup",
            {
                "username": spec["username"],
                "email": spec["email"],
                "password": password,
            },
        )
        print(f"set Silo up with owner {spec['username']}")
        return pair["access_token"]
    if not os.path.exists(PASSWORD_FILE):
        sys.exit(
            "Silo was already set up by hand, so there is no provisioning "
            "account to sign in with. Reset Silo's database, or create an "
            f"admin named {spec['username']} and write its password to "
            f"{PASSWORD_FILE}."
        )
    with open(PASSWORD_FILE) as f:
        password = f.read().strip()
    pair = call(
        "POST",
        "/api/v2/auth/login",
        {"username": spec["username"], "password": password},
    )
    return pair["access_token"]


def apply_settings(token, wanted):
    if not wanted:
        return
    # Settings writes are conditional: If-Match carries the ETag of the read.
    etag = []
    have = call("GET", "/api/v2/admin/settings", token=token, etag=etag) or {}
    changed = {k: v for k, v in wanted.items() if have.get(k) != v}
    if changed:
        call(
            "PUT",
            "/api/v2/admin/settings",
            {"values": changed},
            token=token,
            if_match=etag[0],
        )
        print("changed settings: " + ", ".join(sorted(changed)))


def metadata_installations(token):
    """Metadata capability id -> the installation serving it.

    Chain entries name installations by an id Silo assigns when it installs
    a plugin, so declarations name capabilities ("tmdb") and are resolved
    here. A plugin the deployment document just declared may still be
    installing, hence the wait.
    """
    deadline = time.monotonic() + READY_TIMEOUT
    while True:
        found = {}
        for inst in call("GET", "/api/v2/admin/plugins/installations", token=token)["items"]:
            for cap in inst.get("capabilities") or []:
                if cap.get("type") == "metadata_provider.v1":
                    found[cap["id"]] = inst["id"]
        yield found
        if time.monotonic() > deadline:
            return
        time.sleep(5)


def apply_providers(token, lib_id, wanted):
    """Set the declared levels' chains ({level: [capability, ...]}, first
    runs first); levels not declared keep theirs."""
    have = call("GET", f"/api/v2/libraries/{lib_id}/providers", token=token)["levels"]
    needed = {cap for caps in wanted.values() for cap in caps}
    # Built-in providers such as nfo are not metadata plugins in the
    # installations list, but the chains Silo seeds name their installation.
    seeded = {
        e["capability_id"]: e["plugin_installation_id"]
        for lvl in have
        for e in lvl.get("entries", [])
    }
    for installs in metadata_installations(token):
        installs = {**seeded, **installs}
        if needed <= installs.keys():
            break
    else:
        raise RuntimeError(
            "no installed plugin provides " + ", ".join(sorted(needed - installs.keys()))
        )
    levels = {lvl["content_level"]: lvl for lvl in have}
    changed = False
    for level, caps in wanted.items():
        cur = [
            e["capability_id"]
            for e in sorted(levels.get(level, {}).get("entries", []), key=lambda e: e["priority"])
            if e["enabled"]
        ]
        if cur == caps and len(levels.get(level, {}).get("entries", [])) == len(caps):
            continue
        levels[level] = {
            "content_level": level,
            "entries": [
                {
                    "plugin_installation_id": installs[cap],
                    "capability_id": cap,
                    "priority": i,
                    "enabled": True,
                }
                for i, cap in enumerate(caps)
            ],
        }
        changed = True
    if not changed:
        return False
    body = {
        "levels": [
            {
                "content_level": lvl["content_level"],
                "entries": [
                    {k: e[k] for k in ("plugin_installation_id", "capability_id", "priority", "enabled")}
                    for e in lvl["entries"]
                ],
            }
            for lvl in levels.values()
        ]
    }
    call("PUT", f"/api/v2/libraries/{lib_id}/providers", body, token=token)
    return True


def apply_libraries(token, wanted):
    have = {
        lib["name"]: lib
        for lib in call("GET", "/api/v2/libraries", token=token)["items"]
    }
    failed = []
    for name, decl in wanted.items():
        spec = {k: v for k, v in decl.items() if k != "providers"}
        body = {"name": name, **spec}
        cur = have.get(name)
        try:
            if cur is None:
                cur = call("POST", "/api/v2/libraries", body, token=token)
                print(f"added library {name}")
            elif any(cur.get(k) != v for k, v in spec.items()):
                call("PATCH", f"/api/v2/libraries/{cur['id']}", body, token=token)
                print(f"changed library {name}")
            if decl.get("providers") and apply_providers(token, cur["id"], decl["providers"]):
                print(f"changed metadata providers of {name}")
        except RuntimeError as e:
            print(f"FAILED library {name}: {e}", file=sys.stderr)
            failed.append(name)
    return failed


def main():
    with open(sys.argv[1]) as f:
        spec = json.load(f)
    token = sign_in(spec)
    failed = []
    try:
        apply_settings(token, spec["settings"])
    except RuntimeError as e:
        print(f"FAILED settings: {e}", file=sys.stderr)
        failed.append("settings")
    failed += apply_libraries(token, spec["libraries"])
    try:
        call("POST", "/api/v2/auth/logout", token=token)
    except RuntimeError:
        pass
    if failed:
        sys.exit("not applied: " + ", ".join(failed))


if __name__ == "__main__":
    main()
