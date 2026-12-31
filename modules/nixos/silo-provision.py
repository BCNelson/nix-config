"""Make Silo match what services.silo.provision declares (silo.nix).

Silo keeps libraries and most settings in its database and takes them only
through its admin API, with no API key that a file can supply. So the first
account is ours: on a fresh install this sets Silo up with a local owner
whose random password lives in a 0600 file under the state directory, and
every run signs in with it. People sign in through authentik and are admins
by group, so nobody needs this account by hand.

Each run: settings are written where they differ; libraries, access groups
and declared profiles are matched by name, added when missing and changed
where a declared field differs (undeclared ones are left alone); the sign-in
provider's group mapping is set; and every profile of a non-admin account in
a tiered access group is held to that tier's limits.
"""

import hashlib
import json
import os
import re
import secrets
import sys
import time
import urllib.error
import urllib.parse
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


def paged(path, token):
    """Every item of a cursor-paged list."""
    cursor = None
    while True:
        sep = "&" if "?" in path else "?"
        page = call(
            "GET",
            path + (f"{sep}cursor={urllib.parse.quote(cursor)}" if cursor else ""),
            token=token,
        )
        yield from page["items"]
        info = page.get("page") or {}
        if not info.get("has_more"):
            return
        cursor = info["next_cursor"]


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


def apply_live_tv(token, spec):
    if not spec:
        return
    base = "/api/v2/admin/tv"
    # Silo defaults to everyone. Restrict access before importing any channels.
    etag = []
    settings = call("GET", base + "/settings", token=token, etag=etag)
    wanted = {"access_mode": "restricted", "enabled": True, "live_enabled": True}
    patch = {k: v for k, v in wanted.items() if settings.get(k) != v}
    if patch:
        call("PATCH", base + "/settings", patch, token=token, if_match=etag[0])

    def source(endpoint, url, **fields):
        path = base + "/" + endpoint
        name = "FastChannels"
        matches = [row for row in paged(path, token) if row["name"] == name]
        if len(matches) > 1 or (matches and matches[0].get("kind", "playlist") != "playlist"):
            raise RuntimeError(f"ambiguous {name} entry in {endpoint}")
        current = matches[0] if matches else None
        config = {"url": url, "allow_private": True}
        address = {"playlist": config} if endpoint == "sources" else config
        fields.update(enabled=True, refresh_interval_seconds=900)
        if not current:
            body = {"name": name, **fields, **address}
            if endpoint == "sources":
                body["kind"] = "playlist"
            current = call("POST", path, body, token=token)
            print(f"created {name} {endpoint}")
        else:
            # Only the origin is readable. Replacing the URL resets refresh
            # state, so keep a digest per source instead of writing every tick.
            mark = config_mark("tv", endpoint, current["id"])
            dirty, _ = changed(mark, address)
            body = {k: v for k, v in fields.items() if current.get(k) != v}
            if dirty or not url.startswith(current.get("address_origin", "") + "/"):
                body.update(address)
            if body:
                call("PATCH", path + "/" + current["id"], body, token=token, if_match=current["etag"])
                print(f"updated {name} {endpoint}")
            else:
                return current["id"]
        mark = config_mark("tv", endpoint, current["id"])
        remember(mark, changed(mark, address)[1])
        return current["id"]

    source("guide-sources", spec["guide"])
    return source("sources", spec["playlist"], stream_limit=spec["streamLimit"], new_channels="on", changes_heavily=True)


def apply_sports_access(token, source_id, spec, groups, users):
    # A group allowance alone hides unrated broadcasts under a rating cap.
    # Silo's profile grants admit those broadcasts while keeping rating
    # ceilings for rated programs. Own only this collection's grant list.
    allowed = {groups[name] for name in spec["sportsGroups"]}
    extra = spec["sportsProfiles"]
    path = "/api/v2/admin/tv/collections"
    name = "FastChannels Sports"
    matches = [c for c in paged(path, token) if c["name"] == name]
    if not matches and not (allowed or extra):
        return
    if not matches:
        body = {"name": name, "follows": {"source_id": source_id, "group": "Sports"}}
        matches = [call("POST", path, body, token=token)]
    collection = matches[0]
    follows = [(g["source_id"], g["group"]) for g in collection["groups"]]
    if len(matches) != 1 or collection["channel_ids"] or follows != [(source_id, "Sports")]:
        raise RuntimeError(f"{name} must follow only the FastChannels Sports group")

    wanted = set()
    for username, user in users.items():
        member = user.get("access_group_id") in allowed
        if not user["enabled"] or not (member or username in extra):
            continue
        for profile in profiles_of(token, user["id"]):
            if not profile["is_child"] and (member or profile["name"] in extra[username]):
                wanted.add((user["id"], profile["id"]))

    path += f"/{collection['id']}/profiles"
    have = call("GET", path, token=token)["profiles"]
    if wanted != {(p["user_id"], p["profile_id"]) for p in have}:
        refs = [{"user_id": user, "profile_id": profile} for user, profile in sorted(wanted)]
        call("PUT", path, {"profiles": refs}, token=token)
        print(f"granted {name} to {len(refs)} profiles")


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


ACCESS_GROUP_FIELDS = (
    "name", "description", "is_default", "library_ids", "max_playback_quality",
    "download_allowed", "download_transcode_allowed", "transcode_allowed",
    "audio_transcode_allowed", "max_streams", "max_transcodes",
    "max_remote_stream_bitrate_kbps", "max_local_stream_bitrate_kbps",
    "max_profiles", "allowed_permissions", "requests_allowed",
)


def apply_access_groups(token, wanted):
    """Access groups by name; returns every group's name -> id."""
    have = {g["name"]: g for g in paged("/api/v2/admin/access-groups", token)}
    for name, decl in wanted.items():
        cur = have.get(name)
        if cur is None:
            have[name] = call("POST", "/api/v2/admin/access-groups", {"name": name, **decl}, token=token)
            print(f"added access group {name}")
        elif any(cur.get(k) != v for k, v in decl.items()):
            # A PUT replaces the group, so it carries the fields not declared.
            etag = []
            full = call("GET", f"/api/v2/admin/access-groups/{cur['id']}", token=token, etag=etag)
            body = {k: full[k] for k in ACCESS_GROUP_FIELDS if k in full}
            body.update(decl, name=name)
            call("PUT", f"/api/v2/admin/access-groups/{cur['id']}", body, token=token, if_match=etag[0])
            print(f"changed access group {name}")
    return {name: g["id"] for name, g in have.items()}


def apply_group_mapping(token, mapping, groups):
    """Point the sign-in plugin's provider groups at access groups."""
    inst = next(
        (i for i in call("GET", "/api/v2/admin/plugins/installations", token=token)["items"]
         if i.get("plugin_id") == mapping["plugin"]),
        None,
    )
    if inst is None:
        raise RuntimeError(f"plugin {mapping['plugin']} is not installed")
    path = f"/api/v2/admin/plugins/installations/{inst['id']}/group-mapping"
    etag = []
    cur = call("GET", path, token=token, etag=etag)
    if not cur.get("supported") or not cur.get("provider_active"):
        raise RuntimeError(f"{mapping['plugin']} is not the active sign-in provider with groups")
    rules = [
        {"provider_group_id": r["group"], "provider_group_name": r["group"],
         "access_group_id": groups[r["accessGroup"]]}
        for r in mapping["rules"]
    ]
    fallback = groups[mapping["fallback"]]
    # Confirm whatever namespace the provider reports now: there is only the
    # one provider, so a change of it is never a reason to hold accounts.
    source = cur.get("current_source") or cur.get("source") or ""
    have_rules = [(r["provider_group_id"], r["access_group_id"]) for r in cur.get("rules") or []]
    want_rules = [(r["provider_group_id"], r["access_group_id"]) for r in rules]
    same = all([
        cur.get("state") == "on",
        cur.get("fallback_access_group_id") == fallback,
        (cur.get("source") or "") == source,
        have_rules == want_rules,
    ])
    if not same:
        call("PUT", path, {"enabled": True, "fallback_access_group_id": fallback,
                           "source": source, "rules": rules},
             token=token, if_match=etag[0])
        print(f"set the group mapping of {mapping['plugin']}")


def accounts(token):
    return {u["username"]: u for u in paged("/api/v2/admin/users", token)}


def profiles_of(token, user_id):
    # The list leaves out the limits; each profile's own read has them.
    base = f"/api/v2/admin/users/{user_id}/profiles"
    return [call("GET", f"{base}/{p['id']}", token=token) for p in paged(base, token)]


def apply_profiles(token, wanted, users):
    """Declared profiles on named accounts. An account appears at its
    holder's first sign-in; until then there is nothing to do."""
    for username, decl in wanted.items():
        user = users.get(username)
        if user is None:
            print(f"no account {username} yet; its profiles wait for its first sign-in")
            continue
        have = {p["name"]: p for p in profiles_of(token, user["id"])}
        base = f"/api/v2/admin/users/{user['id']}/profiles"
        for name, fields in decl.items():
            cur = have.get(name)
            if cur is None:
                call("POST", base, {"name": name, **fields}, token=token)
                print(f"added profile {name} to {username}")
            elif any(cur.get(k) != v for k, v in fields.items()):
                call("PATCH", f"{base}/{cur['id']}", fields, token=token)
                print(f"changed profile {name} of {username}")


# A content-rating ceiling as the oldest age it admits, as Silo reads it
# (internal/access/rating.go AgeForCeiling): a US rating admits its whole
# tier, a bare number is an age. Anything else is unknown here and treated as
# looser than any tier.
US_TIERS = {
    "G": 0, "TVY": 0, "TVG": 0,
    "PG": 8, "TVY7": 8, "TVPG": 8,
    "PG13": 14, "TV14": 14,
    "R": 18, "NC17": 18, "TVMA": 18,
}


def ceiling_age(rating):
    token = re.sub(r"[^A-Z0-9]", "", (rating or "").upper())
    if token in US_TIERS:
        return US_TIERS[token]
    if token.isdigit() and int(token) <= 21:
        return int(token)
    return None


def tier_patch(profile, tier):
    """The fields a profile must change to sit within the tier's limits."""
    patch = {}
    if "max_content_rating" in tier:
        age = ceiling_age(profile.get("max_content_rating"))
        if age is None or age > ceiling_age(tier["max_content_rating"]):
            patch["max_content_rating"] = tier["max_content_rating"]
    if tier.get("max_advisory_age") is not None:
        cur = profile.get("max_advisory_age")
        if cur is None or cur > tier["max_advisory_age"]:
            patch["max_advisory_age"] = tier["max_advisory_age"]
    if tier.get("require_advisory_age") and not profile.get("require_advisory_age"):
        patch["require_advisory_age"] = True
    if tier.get("is_child") and not profile.get("is_child"):
        patch["is_child"] = True
    return patch


def apply_tiers(token, tiers, groups, users):
    """Hold every profile of each non-admin account in a tiered access group
    to the tier's limits. Stricter limits a household sets stay."""
    by_group = {groups[name]: (name, tier) for name, tier in tiers.items()}
    for user in users.values():
        if user.get("role") == "admin" or user.get("access_group_id") not in by_group:
            continue
        tier_name, tier = by_group[user["access_group_id"]]
        for prof in profiles_of(token, user["id"]):
            patch = tier_patch(prof, tier)
            if patch:
                call("PATCH", f"/api/v2/admin/users/{user['id']}/profiles/{prof['id']}", patch, token=token)
                print(f"held {user['username']}/{prof['name']} to {tier_name}: {', '.join(sorted(patch))}")


CREDS_FROM = os.environ.get("SILO_CREDS_FROM", "")
CREDS = os.environ.get("CREDENTIALS_DIRECTORY", "")


def read_file(path):
    """A secret file's contents. Paths under silo.service's credentials are
    read from this unit's own credentials directory, which has the same
    files."""
    if CREDS_FROM and CREDS and path.startswith(CREDS_FROM + "/"):
        path = CREDS + path[len(CREDS_FROM):]
    with open(path) as f:
        return f.read().strip()


def resolve_files(value):
    """Replace {"fromFile": path} with the file's contents and
    {"siloApiKey": name} with the key apply_api_keys made, anywhere in
    value."""
    if isinstance(value, dict):
        if set(value) == {"fromFile"}:
            return read_file(value["fromFile"])
        if set(value) == {"siloApiKey"}:
            return read_file(os.path.join(KEYS_DIR, value["siloApiKey"]))
        return {k: resolve_files(v) for k, v in value.items()}
    if isinstance(value, list):
        return [resolve_files(v) for v in value]
    return value


KEYS_DIR = os.path.join(os.path.dirname(PASSWORD_FILE), "api-keys")
KEY_LABEL = "nixos: "


def apply_api_keys(token, names):
    """Owner API keys, labelled "nixos: <name>", each kept in KEYS_DIR/<name>.

    Silo shows a key only when it makes it, so a key is made again when its
    file is gone or Silo no longer has it; keys of names no longer declared
    are removed. Keys made in the app are left alone.
    """
    os.makedirs(KEYS_DIR, mode=0o700, exist_ok=True)
    have = {}
    for k in paged("/api/v2/admin/api-keys", token):
        if k.get("label", "").startswith(KEY_LABEL):
            have.setdefault(k["label"][len(KEY_LABEL):], []).append(k)
    for name in names:
        path = os.path.join(KEYS_DIR, name)
        try:
            with open(path) as f:
                saved = f.read().strip()
        except FileNotFoundError:
            saved = ""
        cur = have.pop(name, [])
        if saved and len(cur) == 1 and cur[0].get("key_prefix") and saved.startswith(cur[0]["key_prefix"]):
            continue
        for k in cur:
            call("DELETE", f"/api/v2/admin/api-keys/{k['id']}", token=token, if_match="*")
        made = call("POST", "/api/v2/admin/api-keys", {"label": KEY_LABEL + name}, token=token)
        tmp = path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(made["key"])
        os.replace(tmp, path)
        print(f"made API key {name}")
    for name, keys in have.items():
        for k in keys:
            call("DELETE", f"/api/v2/admin/api-keys/{k['id']}", token=token, if_match="*")
        try:
            os.remove(os.path.join(KEYS_DIR, name))
        except FileNotFoundError:
            pass
        print(f"removed API key {name}")


def config_mark(kind, name, key):
    return os.path.join(os.path.dirname(PASSWORD_FILE), f"{kind}-{name}-{key}.sha256")


def changed(mark, value):
    """Whether value differs from what this provisioner last wrote under
    mark (Silo hands secrets back redacted, so it can't be asked)."""
    digest = hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()
    try:
        with open(mark) as f:
            return f.read().strip() != digest, digest
    except FileNotFoundError:
        return True, digest


def remember(mark, digest):
    with open(mark, "w") as f:
        f.write(digest)


def upload_plugin(token, path):
    """POST the binary as multipart/form-data; returns the installation."""
    boundary = "silo-provision-" + secrets.token_hex(12)
    with open(path, "rb") as f:
        data = f.read()
    body = (
        f"--{boundary}\r\n"
        'Content-Disposition: form-data; name="archive"; filename="plugin"\r\n'
        "Content-Type: application/octet-stream\r\n\r\n"
    ).encode() + data + f"\r\n--{boundary}--\r\n".encode()
    req = urllib.request.Request(
        URL + "/api/v2/admin/plugins/uploads",
        data=body,
        method="POST",
        headers={
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "Accept": "application/json",
            "Authorization": f"Bearer {token}",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=300) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:400]
        raise RuntimeError(f"upload {path}: {e.code} {detail}") from None
    except (urllib.error.URLError, TimeoutError) as e:
        raise RuntimeError(f"upload {path}: {e}") from None


def apply_uploaded_plugin(token, plugin_id, want):
    installs = {
        i["plugin_id"]: i
        for i in paged("/api/v2/admin/plugins/installations", token)
    }
    inst = installs.get(plugin_id)
    uploaded = False
    if inst is None or inst.get("version") != want["version"]:
        inst = upload_plugin(token, want["file"])
        uploaded = True
        print(f"uploaded plugin {plugin_id} {want['version']}")
        if inst.get("plugin_id") != plugin_id:
            raise RuntimeError(f"{want['file']} is plugin {inst.get('plugin_id')}, not {plugin_id}")
    inst_id = inst["id"]
    if not inst.get("enabled", True):
        call("PUT", f"/api/v2/admin/plugins/installations/{inst_id}", {"enabled": True}, token=token)
    # Saving config restarts the plugin, so only on a change.
    for key, value in want["config"].items():
        resolved = resolve_files(value)
        mark = config_mark("plugin-config", plugin_id, key)
        differs, digest = changed(mark, [inst_id, key, resolved])
        if not differs and not uploaded:
            continue
        call(
            "PUT",
            f"/api/v2/admin/plugins/installations/{inst_id}/config",
            {"key": key, "value": resolved},
            token=token,
        )
        remember(mark, digest)
        print(f"set plugin {plugin_id} config {key}")
    return inst_id


def apply_request_settings(token, wanted):
    if not wanted:
        return
    # The update takes the whole document, so unmanaged keys are sent back
    # as read. It is guarded; "*" is enough, as for integrations.
    have = call("GET", "/api/v2/admin/request-settings", token=token)
    changed = sorted(k for k, v in wanted.items() if have.get(k) != v)
    if changed:
        call(
            "PUT",
            "/api/v2/admin/request-settings",
            {**have, **wanted},
            token=token,
            if_match="*",
        )
        print("changed request settings: " + ", ".join(changed))


def apply_request_integrations(token, wanted):
    if not wanted:
        return
    installs = {
        i["plugin_id"]: i["id"]
        for i in paged("/api/v2/admin/plugins/installations", token)
    }
    have = {
        i["name"]: i
        for i in paged("/api/v2/admin/request-integrations", token)
    }
    for name, w in wanted.items():
        if w["plugin"] not in installs:
            raise RuntimeError(f"request integration {name}: plugin {w['plugin']} is not installed")
        body = {
            "name": name,
            "capability_id": w["capability"],
            "installation_id": str(installs[w["plugin"]]),
            "supported_media_types": w["media_types"],
            "plugin_config": w["config"],
            "enabled": w["enabled"],
            "base_url": w["base_url"],
        }
        cur = have.get(name)
        # The key is write-only: sent when made, and again when it changes.
        mark = config_mark("request-integration", name, "api-key")
        key_differs, digest = False, None
        if w["api_key_file"]:
            key = read_file(w["api_key_file"])
            key_differs, digest = changed(mark, [cur and cur["id"], key])
            if cur is None or key_differs or not cur.get("has_api_key"):
                body["api_key_ref"] = key
        if cur is None:
            made = call("POST", "/api/v2/admin/request-integrations", body, token=token)
            if digest:
                remember(mark, changed(mark, [made["id"], body["api_key_ref"]])[1])
            print(f"added request integration {name}")
            continue
        saved = cur.get("plugin_config") or {}
        differs = any([
            cur.get("capability_id") != body["capability_id"],
            str(cur.get("installation_id")) != body["installation_id"],
            sorted(cur.get("supported_media_types") or []) != sorted(body["supported_media_types"]),
            cur.get("enabled") != body["enabled"],
            (cur.get("base_url") or "") != body["base_url"],
            any(saved.get(k) != v for k, v in body["plugin_config"].items()),
        ])
        if differs or "api_key_ref" in body:
            # A guarded route: "*" takes whatever is saved now.
            call("PUT", f"/api/v2/admin/request-integrations/{cur['id']}", body, token=token, if_match="*")
            if digest:
                remember(mark, digest)
            print(f"changed request integration {name}")


def step(failed, what, fn, *args):
    try:
        return fn(*args)
    except (RuntimeError, KeyError) as e:
        print(f"FAILED {what}: {e}", file=sys.stderr)
        failed.append(what)
        return None


def main():
    with open(sys.argv[1]) as f:
        spec = json.load(f)
    token = sign_in(spec)
    failed = []
    step(failed, "settings", apply_settings, token, spec["settings"])
    source_id = step(failed, "live TV", apply_live_tv, token, spec.get("liveTV"))
    step(failed, "API keys", apply_api_keys, token, spec["api_keys"])
    for plugin_id, want in spec["uploaded_plugins"].items():
        step(failed, f"plugin {plugin_id}", apply_uploaded_plugin, token, plugin_id, want)
    step(failed, "request settings", apply_request_settings, token, spec["request_settings"])
    step(failed, "request integrations", apply_request_integrations, token, spec["request_integrations"])
    failed += apply_libraries(token, spec["libraries"])
    groups = step(failed, "access groups", apply_access_groups, token, spec["access_groups"])
    if groups is not None:
        if spec["group_mapping"]:
            step(failed, "group mapping", apply_group_mapping, token, spec["group_mapping"], groups)
        users = step(failed, "accounts", accounts, token)
        if users is not None:
            step(failed, "profiles", apply_profiles, token, spec["profiles"], users)
            step(failed, "tiers", apply_tiers, token, spec["tiers"], groups, users)
            if source_id:
                step(failed, "sports access", apply_sports_access, token, source_id, spec["liveTV"], groups, users)
    try:
        call("POST", "/api/v2/auth/logout", token=token)
    except RuntimeError:
        pass
    if failed:
        sys.exit("not applied: " + ", ".join(failed))


if __name__ == "__main__":
    main()
