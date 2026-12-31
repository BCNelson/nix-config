"""Reconcile a Forgejo instance against the state declared in Nix.

Run by forgejo-provision.service (./default.nix) as the forgejo user, with the
declared state as a JSON file in argv[1] and every secret as a systemd
credential. Stdlib only.

How it talks to Forgejo:

  * Instance-level things that have no API (creating the provisioning account,
    minting its token, registering runners with a chosen secret) go through
    the `forgejo` CLI, which works on the database directly.
  * Everything else goes through the REST API, using an access token the CLI
    mints at the start of the run and the API deletes at the end. Tokens left
    behind by a crashed run are swept at the next start.

What it never does: delete users, organizations or repositories, or change a
password after the account exists. Those are reported and left alone. The
cheap, regenerable things it manages (Actions secrets, Actions variables,
runners) are tracked in a state file and removed once they leave the config,
unless autoRemove is off.
"""

import json
import os
import secrets
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

TOKEN_PREFIX = "nix-provision-"


def log(msg):
    print(msg, flush=True)


def q(s):
    return urllib.parse.quote(s, safe="")


class ApiError(Exception):
    pass


class Api:
    def __init__(self, base, token=None):
        self.base = base.rstrip("/") + "/api/v1"
        self.token = token

    def call(self, method, path, body=None, allow=()):
        data = None if body is None else json.dumps(body).encode()
        headers = {"Accept": "application/json"}
        if data is not None:
            headers["Content-Type"] = "application/json"
        if self.token:
            headers["Authorization"] = "token " + self.token
        req = urllib.request.Request(
            self.base + path, data=data, method=method, headers=headers
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
                return r.status, (json.loads(raw) if raw else None)
        except urllib.error.HTTPError as e:
            if e.code in allow:
                return e.code, None
            detail = e.read().decode(errors="replace")[:500]
            raise ApiError(f"{method} {path}: HTTP {e.code}: {detail}") from None

    def get(self, path, allow=(404,)):
        status, body = self.call("GET", path, allow=allow)
        return None if status in allow else body

    def list(self, path):
        out, page = [], 1
        sep = "&" if "?" in path else "?"
        while True:
            _, items = self.call("GET", f"{path}{sep}limit=50&page={page}")
            items = items or []
            out.extend(items)
            if len(items) < 50:
                return out
            page += 1


class Provisioner:
    def __init__(self, spec):
        self.spec = spec
        self.forgejo = spec["forgejo"]
        self.admin = spec["adminUser"]
        self.api = Api(spec["apiUrl"])
        self.errors = []
        # Everything currently declared that the state file tracks.
        self.managed = {"runners": [], "secrets": [], "variables": [], "integrations": [], "tagProtections": []}

    # -- helpers ------------------------------------------------------------

    def cred(self, name):
        path = os.path.join(os.environ["CREDENTIALS_DIRECTORY"], name)
        with open(path) as f:
            value = f.read()
        return value[:-1] if value.endswith("\n") else value

    def cli(self, *args, stdin=None):
        r = subprocess.run(
            [self.forgejo, *args],
            input=stdin,
            capture_output=True,
            text=True,
        )
        if r.returncode != 0:
            raise RuntimeError(
                f"forgejo {' '.join(args[:3])}: exit {r.returncode}: "
                + (r.stderr.strip() or r.stdout.strip())[-500:]
            )
        return r.stdout

    def step(self, what, fn, *args):
        """Run one reconcile step; record a failure and carry on with the rest."""
        try:
            fn(*args)
        except Exception as e:  # noqa: BLE001 -- report every failure, then exit 1
            self.errors.append(f"{what}: {e}")
            log(f"ERROR {what}: {e}")

    @staticmethod
    def diff(want, have):
        """Keys of `want` whose value differs from (or is missing in) `have`.

        Fields whose GET name differs from the PATCH name (admin vs is_admin)
        are aliased; anything else not echoed back is always sent, which is
        harmless: PATCH is idempotent.
        """
        aliases = {"admin": "is_admin"}
        out = {}
        for k, v in want.items():
            hk = aliases.get(k, k)
            if hk not in have or have[hk] != v:
                out[k] = v
        return out

    # -- bootstrap: wait, account, token --------------------------------------

    def wait_ready(self):
        deadline = time.monotonic() + 120
        while True:
            try:
                self.api.call("GET", "/version")
                return
            except (urllib.error.URLError, ConnectionError, ApiError) as e:
                if time.monotonic() > deadline:
                    raise RuntimeError(f"Forgejo API never came up: {e}") from None
                time.sleep(2)

    def ensure_admin_account(self):
        # `admin user list` prints a header, then one whitespace-separated row
        # per user with the username in the second column.
        rows = self.cli("admin", "user", "list").splitlines()[1:]
        if any(len(r.split()) > 1 and r.split()[1] == self.admin for r in rows):
            return
        log(f"creating provisioning account {self.admin}")
        self.cli(
            "admin", "user", "create",
            "--username", self.admin,
            "--email", self.spec["adminEmail"],
            "--admin",
            "--random-password",
            "--must-change-password=false",
        )

    def open_token(self):
        name = f"{TOKEN_PREFIX}{int(time.time())}-{secrets.token_hex(4)}"
        out = self.cli(
            "admin", "user", "generate-access-token",
            "--username", self.admin,
            "--token-name", name,
            "--scopes", "all",
            "--raw",
        )
        lines = [line for line in out.splitlines() if line.strip()]
        self.api.token = lines[-1].strip()
        self.token_name = name
        # Sweep tokens a crashed or killed run never got to delete. The admin
        # token API is what lets a token be deleted without the account's
        # password; Forgejo releases without it would leak one token per run.
        status, _ = self.api.call(
            "GET", f"/admin/users/{q(self.admin)}/tokens?limit=1", allow=(404,)
        )
        if status == 404:
            raise RuntimeError(
                "this Forgejo has no /admin/users/{name}/tokens API (17.x has it, "
                f"the 15.x LTS does not); token {name} was left behind"
            )
        for t in self.api.list(f"/admin/users/{q(self.admin)}/tokens"):
            if t["name"].startswith(TOKEN_PREFIX) and t["name"] != name:
                self.api.call(
                    "DELETE", f"/admin/users/{q(self.admin)}/tokens/{t['id']}",
                    allow=(404,),
                )

    def close_token(self):
        if not self.api.token:
            return
        for t in self.api.list(f"/admin/users/{q(self.admin)}/tokens"):
            if t["name"] == self.token_name:
                self.api.call(
                    "DELETE", f"/admin/users/{q(self.admin)}/tokens/{t['id']}",
                    allow=(404,),
                )
        self.api.token = None

    # -- users ----------------------------------------------------------------

    def user(self, name, u):
        cur = self.api.get(f"/users/{q(name)}")
        if cur is None:
            if u.get("passwordCredential"):
                password = self.cred(u["passwordCredential"])
            else:
                # Nobody knows it: the account is for SSO, tokens, or a later
                # `forgejo admin user change-password`.
                password = secrets.token_urlsafe(32)
            body = {
                "username": name,
                "email": u["email"],
                "password": password,
                "must_change_password": u["mustChangePassword"],
                "send_notify": False,
            }
            if u.get("fullName") is not None:
                body["full_name"] = u["fullName"]
            self.api.call("POST", "/admin/users", body)
            log(f"user {name}: created")
            cur = self.api.get(f"/users/{q(name)}") or {}
        want = dict(u.get("settings") or {})
        for key, field in (("email", "email"), ("full_name", "fullName"), ("admin", "admin")):
            if u.get(field) is not None:
                want[key] = u[field]
        # An admin token sees the full user record (email, is_admin,
        # restricted, ...), so the diff is exact for every field it echoes.
        change = self.diff(want, cur)
        if change:
            self.api.call("PATCH", f"/admin/users/{q(name)}", change)
            log(f"user {name}: set {', '.join(sorted(change))}")

    # -- organizations ----------------------------------------------------------

    def org(self, name, o):
        cur = self.api.get(f"/orgs/{q(name)}")
        settings = dict(o.get("settings") or {})
        if cur is None:
            body = {"username": name}
            for k in ("full_name", "description", "website", "location", "visibility"):
                if k in settings:
                    body[k] = settings[k]
            self.api.call("POST", f"/admin/users/{q(self.admin)}/orgs", body)
            log(f"org {name}: created")
            cur = self.api.get(f"/orgs/{q(name)}") or {}
        change = self.diff(settings, cur)
        if change:
            self.api.call("PATCH", f"/orgs/{q(name)}", change)
            log(f"org {name}: set {', '.join(sorted(change))}")
        if o.get("owners"):
            self.org_owners(name, o["owners"])
        self.actions(f"orgs/{name}", f"/orgs/{q(name)}", o.get("actions") or {})

    def org_owners(self, org, owners):
        # Add-only: owners added by hand in the UI stay put.
        teams = self.api.list(f"/orgs/{q(org)}/teams")
        team = next((t for t in teams if t["name"] == "Owners"), None)
        if team is None:
            raise RuntimeError(f"org {org} has no Owners team")
        members = {m["login"] for m in self.api.list(f"/teams/{team['id']}/members")}
        for user in owners:
            if user not in members:
                self.api.call("PUT", f"/teams/{team['id']}/members/{q(user)}")
                log(f"org {org}: added owner {user}")

    # -- repositories -------------------------------------------------------------

    def repo(self, full, r):
        owner, name = full.split("/", 1)
        path = f"/repos/{q(owner)}/{q(name)}"
        cur = self.api.get(path)
        if cur is None and not r.get("createIfMissing", True):
            log(f"repo {full}: does not exist and createIfMissing is off; skipped")
            return
        if cur is None:
            body = {"name": name, **(r.get("create") or {})}
            if self.api.get(f"/orgs/{q(owner)}") is not None:
                self.api.call("POST", f"/orgs/{q(owner)}/repos", body)
            else:
                self.api.call("POST", f"/admin/users/{q(owner)}/repos", body)
            log(f"repo {full}: created")
            cur = self.api.get(path) or {}
        change = self.diff(r.get("settings") or {}, cur)
        if change:
            self.api.call("PATCH", path, change)
            log(f"repo {full}: set {', '.join(sorted(change))}")
        self.actions(f"repos/{full}", path, r.get("actions") or {})
        for user, permission in sorted((r.get("collaborators") or {}).items()):
            if user == owner:
                continue
            is_collab, _ = self.api.call("GET", f"{path}/collaborators/{q(user)}", allow=(404,))
            cur = self.api.get(f"{path}/collaborators/{q(user)}/permission") if is_collab == 204 else None
            if cur is not None and cur.get("permission") == permission:
                continue
            self.api.call("PUT", f"{path}/collaborators/{q(user)}", {"permission": permission})
            log(f"repo {full}: collaborator {user} -> {permission}")
        self.tag_protections(full, path, r.get("tagProtections") or {})

    def tag_protections(self, full, path, declared):
        if not declared:
            return
        # Matched by pattern; protections with other patterns are not ours to touch.
        _, existing = self.api.call("GET", f"{path}/tag_protections")
        have = {t["name_pattern"]: t for t in existing or []}
        for pattern, tp in sorted(declared.items()):
            want = {
                "whitelist_usernames": sorted(tp.get("users") or []),
                "whitelist_teams": sorted(tp.get("teams") or []),
            }
            cur = have.get(pattern)
            # Tracked before the call, so a failed one is still removed later.
            self.managed["tagProtections"].append(f"{full} {pattern}")
            if cur is None:
                _, got = self.api.call("POST", f"{path}/tag_protections", {"name_pattern": pattern, **want})
                log(f"repo {full}: protected tags {pattern}")
            elif {k: sorted(cur.get(k) or []) for k in want} != want:
                _, got = self.api.call("PATCH", f"{path}/tag_protections/{cur['id']}", want)
                log(f"repo {full}: updated tag protection {pattern}")
            else:
                continue
            # Forgejo silently drops users/teams without write access to the repo.
            dropped = {k: sorted(set(want[k]) - set((got or {}).get(k) or [])) for k in want}
            if any(dropped.values()):
                raise RuntimeError(
                    f"tag protection {pattern}: Forgejo dropped {dropped}; they need write access to {full}"
                )

    # -- Actions secrets and variables --------------------------------------------

    def actions(self, scope, path, a):
        for name, credential in sorted((a.get("secrets") or {}).items()):
            # Secret values can't be read back, so they are written every run.
            self.api.call(
                "PUT", f"{path}/actions/secrets/{q(name)}", {"data": self.cred(credential)}
            )
            self.managed["secrets"].append(f"{scope}/{name}")
        if a.get("secrets"):
            log(f"{scope}: wrote {len(a['secrets'])} Actions secret(s)")
        for name, value in sorted((a.get("variables") or {}).items()):
            cur = self.api.get(f"{path}/actions/variables/{q(name)}")
            if cur is None:
                self.api.call("POST", f"{path}/actions/variables/{q(name)}", {"value": value})
                log(f"{scope}: created variable {name}")
            elif cur.get("data") != value:
                self.api.call(
                    "PUT", f"{path}/actions/variables/{q(name)}", {"name": name, "value": value}
                )
                log(f"{scope}: updated variable {name}")
            self.managed["variables"].append(f"{scope}/{name}")

    # -- Authorized Integrations (database) ---------------------------------------

    def db(self):
        d = self.spec["database"]
        if d["type"] != "sqlite3":
            raise RuntimeError("integrations are written to the database, which needs sqlite3")
        con = sqlite3.connect(d["path"], timeout=30)
        con.execute("PRAGMA busy_timeout = 30000")
        con.execute("PRAGMA foreign_keys = ON")
        return con

    def integration(self, name, it):
        owner = self.api.get(f"/users/{q(it['owner'])}")
        if owner is None:
            raise RuntimeError(f"owner {it['owner']} does not exist")
        repo_ids = set()
        for full in it.get("repos") or []:
            o, n = full.split("/", 1)
            r = self.api.get(f"/repos/{q(o)}/{q(n)}")
            if r is None:
                raise RuntimeError(f"repository {full} does not exist")
            repo_ids.add(r["id"])
        scope = ",".join(sorted(set(it["scopes"])))
        rules = json.dumps(it.get("claimRules") or {"rules": []}, separators=(",", ":"), sort_keys=True)
        all_repos = 0 if repo_ids else 1
        now = int(time.time())
        want = (owner["id"], scope, all_repos, rules, name, it.get("description"))
        con = self.db()
        try:
            with con:  # one transaction
                row = con.execute(
                    "SELECT id, user_id, scope, resource_all_repos, claim_rules, name, description"
                    " FROM authorized_integration WHERE issuer = ? AND audience = ?",
                    (it["issuer"], it["audience"]),
                ).fetchone()
                if row is None:
                    cur = con.execute(
                        "INSERT INTO authorized_integration (user_id, scope, resource_all_repos, issuer, audience,"
                        " claim_rules, created_unix, updated_unix, name, description, ui)"
                        " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'generic')",
                        (owner["id"], scope, all_repos, it["issuer"], it["audience"], rules, now, now, name, it.get("description")),
                    )
                    integ_id = cur.lastrowid
                    log(f"integration {name}: created")
                else:
                    integ_id = row[0]
                    have = (row[1], row[2], row[3], json.dumps(json.loads(row[4]), separators=(",", ":"), sort_keys=True), row[5], row[6])
                    if have != want:
                        con.execute(
                            "UPDATE authorized_integration SET user_id = ?, scope = ?, resource_all_repos = ?,"
                            " claim_rules = ?, name = ?, description = ?, updated_unix = ? WHERE id = ?",
                            (*want, now, integ_id),
                        )
                        log(f"integration {name}: updated")
                have_repos = {r[0] for r in con.execute(
                    "SELECT repo_id FROM authorized_integ_resource_repo WHERE integ_id = ?", (integ_id,)
                )}
                for repo_id in have_repos - repo_ids:
                    con.execute(
                        "DELETE FROM authorized_integ_resource_repo WHERE integ_id = ? AND repo_id = ?",
                        (integ_id, repo_id),
                    )
                for repo_id in repo_ids - have_repos:
                    con.execute(
                        "INSERT INTO authorized_integ_resource_repo (integ_id, repo_id, created_unix) VALUES (?, ?, ?)",
                        (integ_id, repo_id, now),
                    )
                if have_repos != repo_ids:
                    log(f"integration {name}: limited to {len(repo_ids) or 'all'} repo(s)")
        finally:
            con.close()
        self.managed["integrations"].append(f"{it['issuer']} {it['audience']}")

    # -- OpenID Connect login sources (database) -----------------------------------

    def login_source(self, name, s):
        # The CLI can write these too, but only with the client secret in argv.
        want = {
            "Provider": "openidConnect",
            "ClientID": s["clientId"],
            "ClientSecret": self.cred(s["secretCredential"]),
            "OpenIDConnectAutoDiscoveryURL": s["discoveryUrl"],
            "Scopes": s["scopes"],
            "IconURL": s.get("iconUrl") or "",
        }
        oauth2 = 6  # models/auth/source.go
        now = int(time.time())
        con = self.db()
        try:
            with con:
                row = con.execute(
                    "SELECT id, type, is_active, cfg FROM login_source WHERE name = ?", (name,)
                ).fetchone()
                if row is None:
                    # Forgejo loads a source it doesn't know yet on first use.
                    con.execute(
                        "INSERT INTO login_source (type, name, is_active, is_sync_enabled, cfg, created_unix, updated_unix)"
                        " VALUES (?, ?, 1, 0, ?, ?, ?)",
                        (oauth2, name, json.dumps(want), now, now),
                    )
                    log(f"login source {name}: created")
                    return
                source_id, kind, active, raw = row
                if kind != oauth2:
                    raise RuntimeError(f"a login source called {name} exists and is not OAuth2")
                have = json.loads(raw)
                # Fields not managed here (say, set in the UI) are kept.
                merged = {**have, **want}
                if merged != have or not active:
                    con.execute(
                        "UPDATE login_source SET is_active = 1, cfg = ?, updated_unix = ? WHERE id = ?",
                        (json.dumps(merged), now, source_id),
                    )
                    log(f"login source {name}: updated; a running Forgejo uses it after its next restart")
        finally:
            con.close()

    # -- runners ----------------------------------------------------------------

    def runner(self, name, rn):
        secret = self.cred(rn["secretCredential"])
        # --secret-stdin is a boolean flag in current Forgejo; `=-` fails to
        # parse ("invalid value "-" for flag -secret-stdin").
        args = ["forgejo-cli", "actions", "register", "--secret-stdin", "--name", name]
        if rn.get("scope"):
            args += ["--scope", rn["scope"]]
        if rn.get("labels") is None:
            # The runner declares its own labels when it connects.
            args.append("--keep-labels")
        else:
            args += ["--labels", ",".join(rn["labels"])]
        # Idempotent: same secret, same record. Prints the runner's UUID.
        runner_uuid = self.cli(*args, stdin=secret).strip()
        log(f"runner {name}: registered as {runner_uuid}")
        self.managed["runners"].append(runner_uuid)

    # -- removal -----------------------------------------------------------------

    def remove(self, kind, key):
        if kind == "tagProtections":
            full, pattern = key.split(" ", 1)
            owner, name = full.split("/", 1)
            path = f"/repos/{q(owner)}/{q(name)}"
            status, existing = self.api.call("GET", f"{path}/tag_protections", allow=(404,))
            for t in (existing or []) if status != 404 else []:
                if t["name_pattern"] == pattern:
                    self.api.call("DELETE", f"{path}/tag_protections/{t['id']}", allow=(404,))
            log(f"repo {full}: removed tag protection {pattern} (no longer declared)")
            return
        if kind == "integrations":
            issuer, audience = key.split(" ", 1)
            con = self.db()
            try:
                with con:
                    row = con.execute(
                        "SELECT id FROM authorized_integration WHERE issuer = ? AND audience = ?", (issuer, audience)
                    ).fetchone()
                    if row:
                        con.execute("DELETE FROM authorized_integ_resource_repo WHERE integ_id = ?", (row[0],))
                        con.execute("DELETE FROM authorized_integration WHERE id = ?", (row[0],))
            finally:
                con.close()
            log(f"integration {audience}: removed (no longer declared)")
            return
        if kind == "runners":
            for r in self.api.list("/admin/actions/runners"):
                if r["uuid"] == key:
                    self.api.call("DELETE", f"/admin/actions/runners/{r['id']}", allow=(404,))
            log(f"runner {key}: removed (no longer declared)")
            return
        # key is orgs/<org>/<NAME> or repos/<owner>/<repo>/<NAME>
        scope, name = key.rsplit("/", 1)
        parts = scope.split("/")
        prefix = "/" + "/".join(q(p) for p in parts)
        kind_path = "secrets" if kind == "secrets" else "variables"
        self.api.call("DELETE", f"{prefix}/actions/{kind_path}/{q(name)}", allow=(404,))
        log(f"{scope}: removed {kind[:-1]} {name} (no longer declared)")

    # -- main ----------------------------------------------------------------------

    def run(self):
        state_path = self.spec["stateFile"]
        try:
            with open(state_path) as f:
                previous = json.load(f)
        except FileNotFoundError:
            previous = {}

        self.wait_ready()
        self.ensure_admin_account()
        self.open_token()
        try:
            for name, s in sorted(self.spec.get("loginSources", {}).items()):
                self.step(f"login source {name}", self.login_source, name, s)
            # Users before orgs (owners), orgs before repos (owners), repos
            # before runners (scope).
            for name, u in sorted(self.spec["users"].items()):
                self.step(f"user {name}", self.user, name, u)
            for name, o in sorted(self.spec["orgs"].items()):
                self.step(f"org {name}", self.org, name, o)
            for name, r in sorted(self.spec["repos"].items()):
                self.step(f"repo {name}", self.repo, name, r)
            for name, rn in sorted(self.spec["runners"].items()):
                self.step(f"runner {name}", self.runner, name, rn)
            # After users and repos (owner, resource repos).
            for name, it in sorted(self.spec.get("integrations", {}).items()):
                self.step(f"integration {name}", self.integration, name, it)

            for name in sorted(previous.get("repos", [])):
                if name not in self.spec["repos"]:
                    log(f"repo {name}: no longer declared; left in place")

            if self.errors:
                # A partial run must not forget anything it was managing:
                # keep the old entries so a later clean run can remove them.
                state = {
                    k: sorted(set(previous.get(k, [])) | set(v))
                    for k, v in self.managed.items()
                }
            else:
                state = {k: sorted(set(v)) for k, v in self.managed.items()}
                if self.spec["autoRemove"]:
                    for kind in ("secrets", "variables", "runners", "integrations", "tagProtections"):
                        for key in sorted(set(previous.get(kind, [])) - set(state[kind])):
                            self.step(f"remove {kind[:-1]} {key}", self.remove, kind, key)
            state["repos"] = sorted(self.spec["repos"])
        finally:
            self.close_token()

        tmp = state_path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(state, f, indent=2)
        os.replace(tmp, state_path)

        if self.errors:
            log(f"{len(self.errors)} step(s) failed:")
            for e in self.errors:
                log(f"  {e}")
            return 1
        log("forgejo provision: up to date")
        return 0


def main():
    with open(sys.argv[1]) as f:
        spec = json.load(f)
    return Provisioner(spec).run()


if __name__ == "__main__":
    sys.exit(main())
