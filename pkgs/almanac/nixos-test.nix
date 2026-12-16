# VM test: the real module (modules/nixos/almanac.nix), so this test and
# romeo run the same unit with the same hardening -- which matters most for
# the Deno sandbox (V8 under systemd's syscall filter).
#
# ./test-mock.py (stdlib Python) stands in for Ollama's /api/embed, an
# OpenAI-compatible chat endpoint scripting one librarian turn, and
# paperless-ngx's REST API.
#
# Covers: pgvector setup, migrations and catalog seeding, bearer auth, writes
# through apply_changes (with duplicate refusal), the embedding worker,
# hybrid search, the sandbox (a query, a type error, denied file access), the
# librarian loop, documents in both stores (upload, attach, extraction,
# capability warnings, reading, search), schema features (identity keys,
# dated links, edge props, views, composed sensor kinds, catalog migrations),
# the web UI and its API auth, OAuth for hosted MCP clients (discovery,
# registration, consent, PKCE, refresh rotation, revocation), the readiness
# check and the
# backup.
#
# Run with: nix build .#almanac-test -L   (needs KVM)
{
  testers,
  almanac,
}:
testers.runNixOSTest {
  name = "almanac";

  nodes.machine = {pkgs, ...}: {
    imports = [../../modules/nixos/almanac.nix ../../modules/nixos/checks];
    virtualisation.memorySize = 3072;
    virtualisation.cores = 2;

    services.postgresql.package = pkgs.postgresql_18;
    # The checks module writes for node-exporter's textfile collector.
    services.prometheus.exporters.node.enable = true;
    services.bcnelson.almanac = {
      enable = true;
      package = almanac;
      tokenFile = pkgs.writeText "token" "vm-token";
      embedding.ollamaUrl = "http://127.0.0.1:9999";
      llm = {
        url = "http://127.0.0.1:9999";
        keyFile = pkgs.writeText "llm-key" "sk-vm";
        model = "mock";
      };
      backup.dir = "/var/backup/almanac";
      stores = {
        files = {
          kind = "fs";
          dir = "/srv/almanac-files";
        };
        paperless = {
          kind = "paperless";
          url = "http://127.0.0.1:9999";
          publicUrl = "https://docs.example";
          tokenFile = pkgs.writeText "pl-token" "pl-token";
        };
      };
      defaultStore = "files";
    };

    # OAuth for hosted MCP clients; no vhost here, so set the issuer directly
    # (on romeo `oauth.enable` derives it from `host`).
    systemd.services.almanac.environment.ALMANAC_OAUTH_ISSUER = "https://almanac.test";

    systemd.services.mock = {
      wantedBy = ["multi-user.target"];
      before = ["almanac.service"];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${./test-mock.py}";
    };

    environment.systemPackages = [pkgs.python3 pkgs.curl pkgs.jq pkgs.enscript pkgs.ghostscript];
    environment.etc."mcp.py".source = ./test-client.py;
  };

  testScript = ''
    import base64
    import hashlib
    import json
    import re
    from urllib.parse import parse_qs, urlparse

    def mcp(tool, args, token="vm-token"):
        out = machine.succeed(f"python3 /etc/mcp.py http://127.0.0.1:8099/mcp {tool} '{json.dumps(args)}' {token}")
        return json.loads(out)

    machine.wait_for_unit("almanac.service")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8099/readyz")

    with subtest("bearer auth"):
        code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:8099/mcp -H 'content-type: application/json' -d '{}'")
        assert code == "401", code

    with subtest("writes"):
        r = mcp("apply_changes", {"ops": [
            {"op": "upsert_node", "tmp": "kitchen", "type": "place", "name": "Kitchen", "props": {"kind": "room"}},
            {"op": "upsert_node", "tmp": "fridge", "type": "appliance", "name": "Kitchen fridge", "aliases": ["fridge"],
             "props": {"make": "Samsung", "warranty_until": "2026-03-04", "location": "tmp:kitchen"}},
            {"op": "log_event", "node": "tmp:fridge", "kind": "maintenance", "at": "2026-03-02", "props": {"task": "replaced water filter", "cost": 45}},
        ]})
        assert r["committed"], r
        dup = mcp("apply_changes", {"ops": [{"op": "upsert_node", "type": "appliance", "name": "kitchen fridge"}]})
        assert not dup["ok"] and "already exists" in dup["errors"][0], dup

    with subtest("embeddings and search"):
        machine.wait_until_succeeds("test \"$(sudo -u postgres psql -tAd almanac -c 'SELECT count(*) FROM docs WHERE embedding IS NULL')\" = 0", timeout=60)
        r = mcp("search", {"text": "water filter"})
        assert r["hits"][0]["kind"] == "event", r
        r = mcp("find", {"trait": "warrantied", "where": {"warranty_until": {"lt": "2027-01-01"}}})
        assert [n["name"] for n in r["nodes"]] == ["Kitchen fridge"], r

    with subtest("sandbox"):
        r = mcp("run_code", {"code": "const xs = await kb.find({type: \"appliance\"});\nreturn xs.map(x => x.props.make);"})
        assert r["ok"] and r["value"] == ["Samsung"], r
        r = mcp("run_code", {"code": "const xs = await kb.find({type: \"appliance\"});\nreturn xs[0].props.nope.toFixed();"})
        assert "type_errors" in r, r
        r = mcp("run_code", {"code": "return await Deno.readTextFile(\"/etc/passwd\");", "check": False})
        assert not r["ok"] and "NotCapable" in r["error"], r

    with subtest("librarian"):
        r = mcp("ask", {"question": "What make is the fridge?"})
        assert r["status"] == "answered" and "Samsung" in r["answer"], r
        machine.succeed("grep -q 'Bearer sk-vm' /tmp/llm.log || grep -q mock /tmp/llm.log")

    with subtest("web ui"):
        machine.succeed("curl -fsS http://127.0.0.1:8099/ | grep -q '<title>almanac</title>'")
        code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8099/api/stats")
        assert code == "401", code
        stats = json.loads(machine.succeed("curl -fsS -H 'X-Authentik-Username: alice' http://127.0.0.1:8099/api/stats"))
        assert stats["nodes"] == 2, stats
        r = json.loads(machine.succeed(
            "curl -fsS -H 'X-Authentik-Username: alice' -H 'content-type: application/json' "
            "-d '{\"ops\":[{\"op\":\"upsert_node\",\"id\":\"Kitchen fridge\",\"props\":{\"serial\":\"X1\"}}]}' http://127.0.0.1:8099/api/apply"))
        assert r["committed"], r
        recent = json.loads(machine.succeed("curl -fsS -H 'Authorization: Bearer vm-token' http://127.0.0.1:8099/api/recent"))
        assert recent["revisions"][0]["actor"] == "web:alice", recent["revisions"][0]

    with subtest("documents"):
        fridge = mcp("get", {"id": "Kitchen fridge"})["id"]
        stores = {s["name"]: s for s in mcp("document_stores", {})["stores"]}
        assert stores["paperless"]["caps"]["ocr"] and not stores["files"]["caps"]["ocr"], stores
        # A real text PDF into the fs store, through the web API.
        machine.succeed("echo 'Extended warranty: covers the compressor until 2028.' | enscript -B -q -p - | ps2pdf - /tmp/warranty.pdf")
        r = json.loads(machine.succeed(f"curl -fsS -H 'X-Authentik-Username: alice' -F file=@/tmp/warranty.pdf -F kind=warranty -F about={fridge} http://127.0.0.1:8099/api/documents/upload"))
        assert r["ok"] and r["node_id"], r
        warranty = r["node_id"]
        machine.succeed("ls /srv/almanac-files/*/*.pdf")
        # An image into a store without OCR: accepted, with a warning naming the store that could read it.
        machine.succeed("printf 'fake' > /tmp/photo.jpg")
        r = json.loads(machine.succeed("curl -fsS -H 'X-Authentik-Username: alice' -F file=@/tmp/photo.jpg -F store=files http://127.0.0.1:8099/api/documents/upload"))
        assert any("paperless" in w for w in r["warnings"]), r
        # Paperless: search its index, attach, read the OCR text.
        found = mcp("search_documents", {"query": "ice maker"})["in_stores"]
        assert found and found[0]["key"] == "7" and found[0]["attached"] is None, found
        r = mcp("attach_document", {"store": "paperless", "key": "7", "about": [fridge], "kind": "manual"})
        manual = r["node_id"]
        assert r["ok"], r
        machine.wait_until_succeeds(f"test \"$(sudo -u postgres psql -tAd almanac -c \"SELECT count(*) FROM doc_text WHERE status = 'ok' AND node_id IN ('{warranty}', '{manual}')\")\" = 2", timeout=60)
        text = mcp("read_document", {"id": manual})["text"]
        assert "TEST button" in text, text
        assert "compressor" in mcp("read_document", {"id": warranty})["text"]
        hits = mcp("search_documents", {"query": "compressor warranty"})["attached"]
        assert any(h["node_id"] == warranty and h["kind"] == "chunk" for h in hits), hits
        # Upload into Paperless (asynchronous consume task).
        r = json.loads(machine.succeed("curl -fsS -H 'X-Authentik-Username: alice' -F file=@/tmp/photo.jpg -F store=paperless http://127.0.0.1:8099/api/documents/upload"))
        assert r["ok"] and not r["warnings"], r
        # Files come back through almanac.
        machine.succeed(f"curl -fsS -H 'X-Authentik-Username: alice' http://127.0.0.1:8099/api/documents/{manual}/file | grep -q 'PDF-1.4 fake'")
        machine.succeed(f"curl -fsS -o /tmp/back.pdf -H 'X-Authentik-Username: alice' http://127.0.0.1:8099/api/documents/{warranty}/file && cmp /tmp/warranty.pdf /tmp/back.pdf")
        machine.succeed(f"curl -fsS -H 'X-Authentik-Username: alice' http://127.0.0.1:8099/api/documents/{warranty}/thumb | grep -q '<svg'")

    with subtest("schema: identity keys, dated links, edge props, views, sensors, migrations"):
        r = mcp("apply_changes", {"ops": [
            {"op": "upsert_node", "tmp": "pc", "type": "computer", "name": "box", "props": {"cpu_model": "Ryzen", "ram_gb": 32}},
            {"op": "upsert_node", "tmp": "pool", "type": "storage_pool", "name": "tank", "props": {"kind": "zfs", "layout": "mirror", "hosted_on": "tmp:pc"}},
            {"op": "upsert_node", "type": "drive", "name": "disk one", "as_of": "2024-01-01",
             "props": {"serial": "SN-1", "capacity_tb": 12, "installed_in": "tmp:pc", "pool": {"id": "tmp:pool", "props": {"vdev": "mirror-0", "role": "data"}}}},
        ]})
        assert r["committed"], r
        dup = mcp("apply_changes", {"ops": [{"op": "upsert_node", "type": "drive", "name": "other", "props": {"serial": "sn-1"}}]})
        assert not dup["ok"] and "serial" in dup["errors"][0], dup
        assert mcp("resolve", {"name": "SN-1"})["candidates"][0]["name"] == "disk one"
        mcp("apply_changes", {"ops": [{"op": "upsert_node", "id": "disk one", "as_of": "2026-06-01", "props": {"installed_in": "Kitchen fridge"}}]})
        edges = {(e["type"], e["node"]["name"]): e for e in mcp("get", {"id": "disk one"})["edges"]}
        assert edges[("installed_in", "box")]["valid_to"] == "2026-06-01", edges
        assert edges[("member_of", "tank")]["props"] == {"role": "data", "vdev": "mirror-0"}, edges
        assert edges[("installed_in", "box")]["valid_from"] == "2024-01-01" and edges[("installed_in", "Kitchen fridge")]["valid_from"] == "2026-06-01", edges
        # Recorded without a date: the start is unknown, not "today".
        mcp("apply_changes", {"ops": [{"op": "upsert_node", "type": "gpu", "name": "old card", "props": {"installed_in": "box"}}]})
        assert [e["valid_from"] for e in mcp("get", {"id": "old card"})["edges"]] == [None]
        summary = mcp("run_view", {"name": "storage_poolSummary", "args": {"id": "tank"}})["result"]
        assert summary["raw_tb"] == 12 and "mirror-0" in summary["members"][0], summary
        assert mcp("run_view", {"name": "computerSummary", "args": {"id": "box"}})["result"]["drives"] == [], "the drive moved out"
        r = mcp("apply_changes", {"ops": [
            {"op": "upsert_node", "tmp": "s", "type": "sensor", "name": "attic", "traits": ["temperature_sensor"], "props": {"ha_entity_id": "sensor.attic"}},
            {"op": "log_event", "node": "tmp:s", "kind": "temperature_reading", "props": {"value_c": 41.5}},
        ]})
        assert r["committed"] and not r["warnings"], r
        machine.succeed("test \"$(sudo -u postgres psql -tAd almanac -c \"SELECT count(*) FROM catalog_migrations WHERE name = '0001-computer-cpu-fields'\")\" = 1")

    def consent_form(page: str) -> tuple[str, str]:
        m = re.search(r'action="(/oauth/consent/[^"]+)".*name="nonce" value="([^"]+)"', page, re.S)
        assert m, page
        return m.group(1), m.group(2)

    with subtest("oauth for hosted clients"):
        base = "http://127.0.0.1:8099"
        hdrs = machine.succeed(f"curl -s -D - -o /dev/null -X POST {base}/mcp -H 'content-type: application/json' -d '{{}}'")
        assert 'resource_metadata="https://almanac.test/.well-known/oauth-protected-resource/mcp"' in hdrs, hdrs
        prm = json.loads(machine.succeed(f"curl -fsS {base}/.well-known/oauth-protected-resource/mcp"))
        assert prm["resource"] == "https://almanac.test/mcp" and prm["authorization_servers"] == ["https://almanac.test"], prm
        asm = json.loads(machine.succeed(f"curl -fsS {base}/.well-known/oauth-authorization-server"))
        assert asm["registration_endpoint"] == "https://almanac.test/oauth/register" and asm["code_challenge_methods_supported"] == ["S256"], asm

        code = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -d '{{\"redirect_uris\":[\"https://evil.example/cb\"]}}' {base}/oauth/register")
        assert code == "400", code
        reg = json.loads(machine.succeed(f"curl -fsS -d '{{\"redirect_uris\":[\"https://claude.ai/api/mcp/auth_callback\"],\"client_name\":\"Claude\"}}' {base}/oauth/register"))
        cid = reg["client_id"]

        verifier = "v" * 64
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        q = (f"response_type=code&client_id={cid}&redirect_uri=https%3A%2F%2Fclaude.ai%2Fapi%2Fmcp%2Fauth_callback"
             f"&state=xyz&code_challenge={challenge}&code_challenge_method=S256&resource=https%3A%2F%2Falmanac.test%2Fmcp")

        def start() -> str:
            # authorize needs no sign-in: it parks the request and sends the
            # browser to a plain consent path (the forward-auth round trip
            # would drop a query string).
            loc = machine.succeed(f"curl -s -o /dev/null -w '%{{redirect_url}}' '{base}/oauth/authorize?{q}'")
            path = urlparse(loc).path
            assert path.startswith("/oauth/consent/") and not urlparse(loc).query, loc
            return path

        def allow(user: str = "alice") -> str:
            page = machine.succeed(f"curl -fsS -H 'X-Authentik-Username: {user}' {base}{start()}")
            action, nonce = consent_form(page)
            return machine.succeed(f"curl -s -o /dev/null -w '%{{redirect_url}}' -H 'X-Authentik-Username: {user}' -d nonce={nonce} -d decision=allow {base}{action}")

        path = start()
        code = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {base}{path}")
        assert code == "401", "consent must need forward auth: " + code
        page = machine.succeed(f"curl -fsS -H 'X-Authentik-Username: alice' {base}{path}")
        assert "<b>Claude</b>" in page and "<b>alice</b>" in page, page
        action, nonce = consent_form(page)
        # Once alice has opened it, nobody else can, and the answer needs the
        # nonce from her page.
        machine.succeed(f"curl -s -H 'X-Authentik-Username: mallory' {base}{path} | grep -q 'Request expired'")
        machine.succeed(f"curl -s -H 'X-Authentik-Username: mallory' -d nonce={nonce} -d decision=allow {base}{action} | grep -q 'Request expired'")
        machine.succeed(f"curl -s -H 'X-Authentik-Username: alice' -d nonce=guess -d decision=allow {base}{action} | grep -q 'Request expired'")
        loc = machine.succeed(f"curl -s -o /dev/null -w '%{{redirect_url}}' -H 'X-Authentik-Username: alice' -d nonce={nonce} -d decision=allow {base}{action}")
        assert loc.startswith("https://claude.ai/api/mcp/auth_callback?code="), loc
        params = parse_qs(urlparse(loc).query)
        assert params["state"] == ["xyz"] and params["iss"] == ["https://almanac.test"], params
        authcode = params["code"][0]

        form = f"-d grant_type=authorization_code -d client_id={cid} -d code={authcode} --data-urlencode redirect_uri=https://claude.ai/api/mcp/auth_callback"
        bad = machine.succeed(f"curl -s {form} -d code_verifier=wrong {base}/oauth/token")
        assert json.loads(bad)["error"] == "invalid_grant", bad
        # The failed attempt spent the code (single use), so sign in again.
        loc = allow()
        authcode = parse_qs(urlparse(loc).query)["code"][0]
        form = f"-d grant_type=authorization_code -d client_id={cid} -d code={authcode} --data-urlencode redirect_uri=https://claude.ai/api/mcp/auth_callback"
        tok = json.loads(machine.succeed(f"curl -fsS {form} -d code_verifier={verifier} {base}/oauth/token"))
        assert tok["token_type"] == "Bearer" and tok["expires_in"] == 3600, tok
        replay = machine.succeed(f"curl -s {form} -d code_verifier={verifier} {base}/oauth/token")
        assert json.loads(replay)["error"] == "invalid_grant", replay

        # The access token works on /mcp, and writes carry the user.
        r = mcp("apply_changes", {"ops": [{"op": "upsert_node", "type": "note", "name": "Written over OAuth"}]}, token=tok["access_token"])
        assert r["committed"], r
        actor = machine.succeed("sudo -u postgres psql -tAd almanac -c \"SELECT actor FROM revisions WHERE entity_kind = 'node' ORDER BY id DESC LIMIT 1\"").strip()
        assert actor.endswith("@alice"), actor

        new = json.loads(machine.succeed(f"curl -fsS -d grant_type=refresh_token -d client_id={cid} -d refresh_token={tok['refresh_token']} {base}/oauth/token"))
        again = machine.succeed(f"curl -s -d grant_type=refresh_token -d client_id={cid} -d refresh_token={tok['refresh_token']} {base}/oauth/token")
        assert json.loads(again)["error"] == "invalid_grant", "refresh tokens rotate: " + again
        mcp("search", {"query": "fridge"}, token=new["access_token"])

        conns = json.loads(machine.succeed(f"curl -fsS -H 'X-Authentik-Username: alice' {base}/api/connections"))["connections"]
        live = [c for c in conns if c["active"]]
        assert len(live) == 1 and live[0]["client"] == "Claude" and live[0]["user"] == "alice", conns
        machine.succeed(f"curl -fsS -X POST -H 'X-Authentik-Username: alice' {base}/api/connections/{live[0]['id']}/revoke")
        machine.fail(f"python3 /etc/mcp.py {base}/mcp search '{{\"query\": \"fridge\"}}' {new['access_token']}")
        # The static token is unaffected.
        mcp("search", {"query": "fridge"})

    with subtest("check and backup"):
        machine.succeed("systemctl start check-almanac.service")
        machine.succeed("systemctl start almanac-db-backup.service")
        machine.succeed("ls /var/backup/almanac/almanac-*.dump")
  '';
}
