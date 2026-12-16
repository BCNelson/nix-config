# End to end: Forgejo 17 trusting foreman's JWTs through an Authorized
# Integration that modules/nixos/forgejoProvision declares, with no forge token
# anywhere.
#
# One machine: Forgejo (sqlite), forgejo-provision (bot user, repo,
# collaborator, integration with a declared audience), and foreman serving
# its issuer metadata over HTTPS (nginx, a test CA the system trusts).
#
# Proves: a foreman workflow can clone, push a branch, open a PR and comment
# as the bot using only minted JWTs; a workflow the claim rules don't allow is
# rejected; the integration lands in the database exactly as declared.
#
# Run with: nix build .#foreman-forgejo-test -L   (needs KVM)
{
  testers,
  foreman,
}:
testers.runNixOSTest {
  name = "foreman-forgejo";

  nodes.machine = {pkgs, ...}: let
    certs = pkgs.runCommand "foreman-test-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir $out && cd $out
      openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 3650 -subj /CN=test-ca
      openssl req -newkey rsa:2048 -nodes -keyout foreman.key -out foreman.csr -subj /CN=foreman.test
      printf 'subjectAltName=DNS:foreman.test' > ext
      openssl x509 -req -in foreman.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out foreman.crt -days 3650 -extfile ext
    '';
    audience = "foreman-e2e-audience";
    workflows = pkgs.runCommand "e2e-workflows" {} ''
      mkdir -p $out
      cat > $out/allowed.yaml <<'EOF'
      name: forge-e2e
      steps:
        - {id: co, kind: git.checkout, with: {repo: alice/infra, ref: main, branch: foreman/e2e}}
        - {id: edit, kind: shell.run, needs: [co], with: {cmd: "echo hello from foreman > repo/hello.txt"}}
        - {id: push, kind: git.commit_push, needs: [edit], with: {message: "add hello"}}
        - {id: pr, kind: forge.open_pr, needs: [push], with: {repo: alice/infra, head: foreman/e2e, title: "e2e PR", body: "opened with a JWT"}}
        - {id: c, kind: forge.comment, needs: [pr], with: {repo: alice/infra, issue: "{{ steps.pr.output.number }}", body: "commented with a JWT"}}
        - {id: prs, kind: forge.pr_list, needs: [c], with: {repo: alice/infra, head_prefix: "foreman/"}}
        # A reused branch rebuilt from main (fresh) and force-pushed: the
        # same PR, now holding only the new commit.
        - {id: redo, kind: git.checkout, needs: [prs], with: {repo: alice/infra, ref: main, branch: foreman/e2e, fresh: true, dir: redo}}
        - {id: edit2, kind: shell.run, needs: [redo], with: {cmd: "echo again > redo/again.txt"}}
        - {id: push2, kind: git.commit_push, needs: [edit2], with: {dir: redo, message: "redo", force: true}}
        - {id: pr2, kind: forge.open_pr, needs: [push2], with: {repo: alice/infra, head: foreman/e2e, title: "e2e PR v2"}}
      EOF
      cat > $out/api.yaml <<'EOF'
      name: forge-api
      steps:
        - {id: c, kind: forge.comment, with: {repo: alice/infra, issue: 1, body: "API call with a JWT"}}
        # forge.issue: open once per key, comment on repeats, close, and a
        # second close finds nothing.
        - {id: open, kind: forge.issue, needs: [c], with: {repo: alice/infra, key: "alert:x", title: "alert x", body: "first"}}
        - {id: again, kind: forge.issue, needs: [open], with: {repo: alice/infra, key: "alert:x", title: "alert x", body: "second"}}
        - {id: close, kind: forge.issue, needs: [again], with: {repo: alice/infra, key: "alert:x", body: "resolved", close: true}}
        - {id: none, kind: forge.issue, needs: [close], with: {repo: alice/infra, key: "alert:x", body: "resolved", close: true}}
        # Closed within reopen_within: reopened. Without reopen_within: a new
        # issue that links the old one. issue_find reads the history back.
        - {id: reopen, kind: forge.issue, needs: [none], with: {repo: alice/infra, key: "alert:x", title: "alert x", body: "third", reopen_within: 1h}}
        - {id: find, kind: forge.issue_find, needs: [reopen], with: {repo: alice/infra, key: "alert:x"}}
        - {id: close2, kind: forge.issue, needs: [find], with: {repo: alice/infra, key: "alert:x", body: "resolved again", close: true}}
        - {id: fresh, kind: forge.issue, needs: [close2], with: {repo: alice/infra, key: "alert:x", title: "alert x", body: "fourth"}}
        - {id: missing, kind: forge.issue_find, needs: [fresh], with: {repo: alice/infra, key: "alert:nope"}}
        # Another key joins the open issue (alias_of); later calls for it
        # land there. A non-foreman issue (#1) is never joined.
        - {id: list, kind: forge.issue_list, needs: [missing], with: {repo: alice/infra, prefix: "alert:", contains: "alert x"}}
        - {id: join, kind: forge.issue, needs: [list], with: {repo: alice/infra, key: "alert:y", title: "alert y", body: "same cause", alias_of: "{{ steps.fresh.output.number }}"}}
        - {id: joinfind, kind: forge.issue_find, needs: [join], with: {repo: alice/infra, key: "alert:y"}}
        - {id: nojoin, kind: forge.issue, needs: [joinfind], with: {repo: alice/infra, key: "alert:z", title: "alert z", body: "own issue", alias_of: 1}}
      EOF
      cat > $out/denied.yaml <<'EOF'
      name: not-allowed
      steps:
        - {id: c, kind: forge.comment, with: {repo: alice/infra, issue: 1, body: "should be rejected"}}
      EOF
    '';
  in {
    imports = [
      ../../modules/nixos/forgejoProvision
      ../../modules/nixos/foreman.nix
      ../../modules/nixos/checks
    ];
    virtualisation = {
      memorySize = 3072;
      diskSize = 4096;
    };
    networking.hosts."127.0.0.1" = ["foreman.test"];
    security.pki.certificateFiles = ["${certs}/ca.crt"];
    environment.systemPackages = [pkgs.curl pkgs.jq pkgs.sqlite];
    environment.etc."provision/alice-password" = {
      text = "correct horse battery";
      mode = "0400";
    };

    services = {
      forgejo = {
        enable = true;
        package = pkgs.forgejo;
        settings = {
          server = {
            DOMAIN = "localhost";
            HTTP_PORT = 3000;
            ROOT_URL = "http://localhost:3000/";
          };
          # foreman.test is 127.0.0.1 here; Forgejo's integration client only
          # contacts external addresses unless told otherwise. (In production
          # the issuer is a public address and this stays off.)
          authorized_integration.ALLOW_LOCALNETWORKS = true;
        };
      };
      forgejo.provision = {
        enable = true;
        users = {
          alice = {
            email = "alice@example.com";
            admin = true;
            passwordFile = "/etc/provision/alice-password";
          };
          foreman.email = "foreman@example.com";
        };
        repos."alice/infra" = {
          create = {
            auto_init = true;
            default_branch = "main";
          };
          collaborators.foreman = "write";
        };
        integrations.foreman = {
          owner = "foreman";
          issuer = "https://foreman.test";
          inherit audience;
          scopes = ["write:repository" "write:issue"];
          repos = ["alice/infra"];
          claimRules.rules = [
            {
              claim = "workflow";
              compare = "in";
              values = ["forge-e2e" "forge-api"];
            }
          ];
          description = "foreman workflows";
        };
      };

      postgresql = {
        enable = true;
        package = pkgs.postgresql_18;
      };
      prometheus.exporters.node.enable = true;
      bcnelson.foreman = {
        enable = true;
        package = foreman;
        baseUrl = "https://foreman.test";
        issuer.enable = true;
        workflows = ["${workflows}"];
        connections.forgejo = {
          kind = "forgejo";
          url = "http://localhost:3000";
          inherit audience;
        };
      };

      nginx = {
        enable = true;
        virtualHosts."foreman.test" = {
          onlySSL = true;
          sslCertificate = "${certs}/foreman.crt";
          sslCertificateKey = "${certs}/foreman.key";
          locations."/".proxyPass = "http://127.0.0.1:8470";
        };
      };
    };
  };

  testScript = ''
    import json

    machine.wait_for_unit("forgejo-provision.service")
    machine.wait_for_unit("foreman.service")
    machine.wait_for_unit("foreman-worker.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_until_succeeds("curl -fsS https://foreman.test/.well-known/jwks.json | jq -e '.keys[0].kid'")

    alice = "curl -fsS -u 'alice:correct horse battery' http://localhost:3000/api/v1"

    with subtest("the integration is in the database as declared"):
        row = machine.succeed(
            "sudo -u forgejo sqlite3 /var/lib/forgejo/data/forgejo.db "
            "\"select u.name, a.issuer, a.audience, a.scope, a.resource_all_repos, a.claim_rules "
            "from authorized_integration a join user u on u.id = a.user_id\""
        ).strip()
        print(row)
        owner, issuer, aud, scope, all_repos, rules = row.split("|", 5)
        assert (owner, issuer, aud) == ("foreman", "https://foreman.test", "foreman-e2e-audience"), row
        assert scope == "write:issue,write:repository" and all_repos == "0", row
        assert json.loads(rules)["rules"][0]["values"] == ["forge-e2e", "forge-api"], rules
        perm = json.loads(machine.succeed(f"{alice}/repos/alice/infra/collaborators/foreman/permission"))
        assert perm["permission"] == "write", perm

    with subtest("a second provisioning run changes nothing"):
        machine.succeed("systemctl restart forgejo-provision.service")
        inv = machine.succeed("systemctl show -p InvocationID --value forgejo-provision.service").strip()
        out = machine.succeed(f"journalctl -o cat _SYSTEMD_INVOCATION_ID={inv}")
        assert "up to date" in out and "integration" not in out and "collaborator" not in out, out

    token = machine.succeed(
        "sudo -u foreman foreman token create --name e2e --scope 'workflow:*:trigger' --scope 'run:*:read' 2>/dev/null"
    ).strip()
    api = "http://127.0.0.1:8470/api/v1"
    auth = f"-H 'Authorization: Bearer {token}'"

    def run(wf):
        rid = json.loads(machine.succeed(f"curl -fsS {auth} -d '{{}}' {api}/workflows/{wf}/trigger"))["run_id"]
        machine.wait_until_succeeds(
            f"curl -fsS {auth} {api}/runs/{rid} | jq -e '.status | IN(\"succeeded\", \"failed\", \"cancelled\")'", timeout=180
        )
        r = json.loads(machine.succeed(f"curl -fsS {auth} {api}/runs/{rid}"))
        print(machine.succeed(f"curl -fsS {auth} {api}/runs/{rid}/log | jq -r '.[] | \"[\\(.step_id)] \\(.line)\"'"))
        return r

    with subtest("the REST API accepts a minted JWT"):
        machine.succeed(f"{alice}/repos/alice/infra/issues -H 'Content-Type: application/json' -d '{{\"title\": \"t\"}}'")
        r = run("forge-api")
        if r["status"] != "succeeded":
            print("JWT error:", r["steps"][0]["error"]["message"][:200])
            print("JWKS via nginx:", machine.succeed("curl -fsS https://foreman.test/.well-known/jwks.json | jq -c '[.keys[].kid]'"))
            print("discovery:", machine.succeed("curl -fsS https://foreman.test/.well-known/openid-configuration"))
            print(machine.succeed("journalctl -u forgejo --no-pager | grep -iE 'jwk|keyfunc|integration|foreman.test' | tail -15"))
        assert r["status"] == "succeeded", r
        comments = json.loads(machine.succeed(f"{alice}/repos/alice/infra/issues/1/comments"))
        assert comments[-1]["user"]["login"] == "foreman", comments
        out = {s["step_id"]: s["output"] for s in r["steps"]}
        n = out["open"]["number"]
        assert out["open"]["created"] and out["again"] == {**out["again"], "number": n, "created": False}, out
        assert out["close"]["closed"] and out["close"]["number"] == n, out
        assert out["none"]["number"] is None and not out["none"]["closed"], out
        issue = json.loads(machine.succeed(f"{alice}/repos/alice/infra/issues/{n}"))
        assert issue["state"] == "closed" and issue["user"]["login"] == "foreman" and "<!-- foreman:issue:alert:x -->" in issue["body"], issue
        fire = "\n\n<!-- foreman:fire -->"
        bodies = [c["body"] for c in json.loads(machine.succeed(f"{alice}/repos/alice/infra/issues/{n}/comments"))]
        assert bodies == ["second" + fire, "resolved", "third" + fire, "resolved again"], bodies
        assert out["reopen"]["reopened"] and out["reopen"]["number"] == n, out
        f = out["find"]
        assert f["found"] and f["open"] and f["number"] == n and f["occurrences"] == 3, f
        assert [c["body"] for c in f["comments"]] == ["second", "resolved", "third"] and f["body"] == "first", f
        assert out["fresh"]["created"] and out["fresh"]["number"] != n and out["fresh"]["previous"] == n, out
        fresh = json.loads(machine.succeed(f"{alice}/repos/alice/infra/issues/{out['fresh']['number']}"))
        assert f"Previously #{n}." in fresh["body"], fresh
        assert out["missing"]["found"] is False and out["missing"]["occurrences"] == 0, out
        m = out["fresh"]["number"]
        assert out["list"]["numbers"] == [m] and out["list"]["issues"][0]["body"].startswith("fourth"), out["list"]
        assert out["join"]["joined"] and out["join"]["number"] == m and not out["join"]["created"], out["join"]
        assert out["joinfind"]["found"] and out["joinfind"]["number"] == m, out["joinfind"]
        joined = json.loads(machine.succeed(f"{alice}/repos/alice/infra/issues/{m}"))
        assert "<!-- foreman:issue:alert:x -->" in joined["body"] and "<!-- foreman:issue:alert:y -->" in joined["body"], joined
        jc = [c["body"] for c in json.loads(machine.succeed(f"{alice}/repos/alice/infra/issues/{m}/comments"))]
        assert jc[-1] == "same cause" + fire, jc
        assert out["nojoin"]["created"] and not out["nojoin"]["joined"] and out["nojoin"]["number"] not in (1, m), out["nojoin"]

    with subtest("clone, push, PR and comment with nothing but minted JWTs"):
        r = run("forge-e2e")
        assert r["status"] == "succeeded", r
        steps = {s["step_id"]: s for s in r["steps"]}
        n = steps["pr"]["output"]["number"]
        pr = json.loads(machine.succeed(f"{alice}/repos/alice/infra/pulls/{n}"))
        assert pr["user"]["login"] == "foreman" and pr["head"]["ref"] == "foreman/e2e", pr
        prs = steps["prs"]["output"]
        assert prs["numbers"] == [n] and prs["prs"][0]["files"] == ["hello.txt"], prs
        assert steps["redo"]["output"]["restored"] == "false", steps["redo"]["output"]
        assert steps["push2"]["output"]["files"] == ["again.txt"], steps["push2"]["output"]
        assert steps["pr2"]["output"]["number"] == n and not steps["pr2"]["output"]["created"], steps["pr2"]["output"]
        commits = json.loads(machine.succeed(f"{alice}/repos/alice/infra/commits?sha=foreman/e2e&limit=2"))
        assert commits[0]["commit"]["message"].strip() == "redo", commits
        assert commits[1]["sha"] == json.loads(machine.succeed(f"{alice}/repos/alice/infra/branches/main"))["commit"]["id"], commits
        comments = json.loads(machine.succeed(f"{alice}/repos/alice/infra/issues/{n}/comments"))
        assert comments[-1]["user"]["login"] == "foreman" and comments[-1]["body"] == "commented with a JWT", comments

    with subtest("a workflow outside the claim rules is rejected"):
        r = run("not-allowed")
        assert r["status"] == "failed", r
        err = r["steps"][0]["error"]["message"]
        assert "401" in err or "403" in err, err
  '';
}
