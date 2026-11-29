# VM test: the real module (modules/nixos/foreman.nix), so this test and
# romeo run the same units: server + worker, PostgreSQL 18 (uuidv7()), peer
# auth, LoadCredential secrets, a local and a rootless-Podman environment.
#
# A small mock (stdlib Python) stands in for an OpenAI-compatible LLM and for
# ntfy; a scripted `claude` stands in for Claude Code.
#
# Covers: migrations + readiness, API tokens and scopes over HTTP, a shell
# DAG in the local environment, a step inside a rootless container, an LLM
# step, an agent step (credential injection, session id), an HMAC webhook,
# an approval that notifies ntfy and is resolved from the host, a worker
# restart mid-step that the retry survives, backups and the health check.
#
# Run with: nix build .#foreman-test -L   (needs KVM)
{
  testers,
  foreman,
}:
testers.runNixOSTest {
  name = "foreman";

  nodes.machine = {pkgs, ...}: let
    mock = pkgs.writeText "mock.py" ''
      import json, http.server
      class H(http.server.BaseHTTPRequestHandler):
          def do_POST(self):
              body = self.rfile.read(int(self.headers.get("content-length", 0)))
              with open("/tmp/mock.log", "a") as f:
                  f.write(self.path + " " + str(self.headers.get("authorization")) + " " + body.decode() + "\n")
              if self.path.endswith("/chat/completions"):
                  out = {"id": "c", "object": "chat.completion", "created": 0, "model": "m",
                         "choices": [{"index": 0, "finish_reason": "stop",
                                      "message": {"role": "assistant", "content": "mock says hi"}}],
                         "usage": {"prompt_tokens": 1, "completion_tokens": 3, "total_tokens": 4}}
              else:
                  out = {"id": "n"}
              data = json.dumps(out).encode()
              self.send_response(200)
              self.send_header("content-type", "application/json")
              self.send_header("content-length", str(len(data)))
              self.end_headers()
              self.wfile.write(data)
      http.server.HTTPServer(("127.0.0.1", 9999), H).serve_forever()
    '';
    # Like Claude Code, files transcripts under $HOME by working directory and
    # refuses to resume a session it can't find there.
    fakeClaude = pkgs.writeShellScriptBin "claude" ''
      cat >/dev/null
      echo "key=$ANTHROPIC_API_KEY" > "$WORKSPACE/claude-env"
      projects="$HOME/.claude/projects/$(pwd | tr -c 'A-Za-z0-9\n' -)"
      session=vm-session
      for a in "$@"; do
        if [ "''${prev:-}" = --resume ]; then session=$a; echo resumed > "$WORKSPACE/claude-resumed"; fi
        prev=$a
      done
      if [ -e "$WORKSPACE/claude-resumed" ] && [ ! -f "$projects/$session.jsonl" ]; then
        echo "No conversation found with session ID: $session" >&2
        exit 1
      fi
      mkdir -p "$projects" && echo '{}' >> "$projects/$session.jsonl"
      echo '{"type":"system","subtype":"init","session_id":"vm-session","model":"fake"}'
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"done in the VM"}]}}'
      echo '{"type":"result","subtype":"success","is_error":false,"result":"done in the VM","session_id":"vm-session","total_cost_usd":0.01,"num_turns":1}'
    '';
    secret = name: value: pkgs.writeText name value;
    workflows = pkgs.runCommand "vm-workflows" {} ''
      mkdir -p $out
      cat > $out/local.yaml <<'EOF'
      name: vm-local
      steps:
        - {id: a, kind: shell.run, with: {cmd: "echo hello {{ input.who }} | tr a-z A-Z"}}
        - {id: b, kind: transform, needs: [a], with: {value: "{{ steps.a.output.stdout }}!"}}
      EOF
      cat > $out/podman.yaml <<'EOF'
      name: vm-podman
      steps:
        - {id: inside, kind: shell.run, with: {environment: box, cmd: "test -f /run/.containerenv && echo in-a-container && id -u > uid.txt", parse: {uid: "file:uid.txt"}}}
      EOF
      cat > $out/llm.yaml <<'EOF'
      name: vm-llm
      steps:
        - {id: ask, kind: llm.complete, with: {provider: mock/gpt, prompt: "hello?"}}
      EOF
      cat > $out/agent.yaml <<'EOF'
      name: vm-agent
      steps:
        - {id: work, kind: agent.run, with: {prompt: "do the thing", session_key: vm, foreman_tools: false}}
        - {id: env, kind: shell.run, needs: [work], with: {cmd: "cat claude-env"}}
      EOF
      cat > $out/hook.yaml <<'EOF'
      name: hooky
      triggers: [{webhook: {auth: hmac_forgejo}}]
      steps:
        - {id: n, kind: transform, with: {value: "{{ input.payload.n }}"}}
      EOF
      cat > $out/gated.yaml <<'EOF'
      name: vm-gated
      steps:
        - {id: ask, kind: wait.approval, with: {title: "VM approval", form: {action: [go, stop]}, timeout: 1h}}
        - {id: after, kind: noop, needs: [ask], if: "steps.ask.output.action == 'go'"}
      EOF
      cat > $out/slow.yaml <<'EOF'
      name: vm-slow
      steps:
        - {id: s, kind: shell.run, retry: {max_attempts: 3, backoff: 1s}, with: {cmd: "sleep 8; echo survived"}}
      EOF
    '';
  in {
    imports = [../../modules/nixos/foreman.nix ../../modules/nixos/checks];
    virtualisation = {
      memorySize = 3072;
      diskSize = 4096;
    };
    services = {
      postgresql = {
        enable = true;
        package = pkgs.postgresql_18;
      };
      # The checks module writes for node-exporter's textfile collector.
      prometheus.exporters.node.enable = true;
      bcnelson.foreman = {
        enable = true;
        package = foreman;
        backup.dir = "/var/backup/foreman";
        podman.enable = true;
        workflows = ["${workflows}"];
        environments = {
          local.packages = [fakeClaude pkgs.jq];
          box = {
            backend = "podman";
            # pasta, as on romeo: the restart regression only shows with it.
            network = "pasta";
            # Keep the image tiny: the VM's disk is slow.
            includeBase = false;
          };
        };
        connections = {
          mock = {
            kind = "openai_compat";
            url = "http://127.0.0.1:9999/v1/";
            tokenFile = secret "mock-key" "mock-key";
          };
          anthropic = {
            kind = "anthropic";
            tokenFile = secret "anthropic-key" "sk-ant-vm-test";
          };
          ntfy = {
            kind = "ntfy";
            url = "http://127.0.0.1:9999/ntfy/vm-topic";
          };
        };
        notifyConnection = "ntfy";
        issuer.enable = true;
        webhooks.hooky = {
          kind = "hmac_forgejo";
          secretFile = secret "hook-secret" "whsecret";
        };
      };
    };
    systemd.services.mock = {
      wantedBy = ["multi-user.target"];
      before = ["foreman.service"];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${mock}";
    };
    environment.systemPackages = [pkgs.curl pkgs.jq pkgs.openssl];
  };

  testScript = ''
    import json

    machine.wait_for_unit("foreman.service")
    machine.wait_for_unit("foreman-worker.service")
    machine.wait_for_open_port(8470)
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8470/readyz | grep -x ready")

    token = machine.succeed(
        "sudo -u foreman foreman token create --name vm --scope 'workflow:*:trigger' --scope 'run:*:read' 2>/dev/null"
    ).strip()
    api = "http://127.0.0.1:8470/api/v1"
    auth = f"-H 'Authorization: Bearer {token}'"

    def trigger(wf, inp="{}"):
        out = machine.succeed(f"curl -fsS {auth} -d '{{\"input\": {inp}}}' {api}/workflows/{wf}/trigger")
        o = json.loads(out)
        assert o["outcome"] == "started", o
        return o["run_id"]

    def finish(run, want="succeeded", timeout=120):
        try:
            machine.wait_until_succeeds(
                f"curl -fsS {auth} {api}/runs/{run} | jq -e '.status | IN(\"succeeded\", \"failed\", \"cancelled\")'", timeout=timeout
            )
        except Exception:
            print(machine.succeed(f"curl -fsS {auth} {api}/runs/{run}; curl -fsS {auth} {api}/runs/{run}/log"))
            print(machine.succeed("journalctl -u foreman-worker --no-pager | tail -60"))
            raise
        r = json.loads(machine.succeed(f"curl -fsS {auth} {api}/runs/{run}"))
        if r["status"] != want:
            print(machine.succeed(f"curl -fsS {auth} {api}/runs/{run}/log"))
        assert r["status"] == want, r
        return {s["step_id"]: s for s in r["steps"]}

    with subtest("workflows were registered at start"):
        machine.succeed("journalctl -u foreman | grep -q 'vm-local'")
        machine.succeed("sudo -u foreman foreman runs >/dev/null")

    with subtest("scopes are enforced"):
        machine.fail(f"curl -fsS {api}/workflows/vm-local/trigger -d '{{}}'")
        code = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {auth} {api}/tokens")
        assert code == "403", code

    with subtest("shell DAG in the local environment"):
        steps = finish(trigger("vm-local", '{"who": "vm"}'))
        assert steps["b"]["output"] == "HELLO VM!", steps

    with subtest("a step inside a rootless podman container"):
        steps = finish(trigger("vm-podman"), timeout=180)
        assert steps["inside"]["output"]["stdout"].startswith("in-a-container"), steps
        # keep-id: the container runs as the foreman user.
        assert steps["inside"]["output"]["uid"].strip() == "1012", steps

    with subtest("an LLM step against the mock provider"):
        steps = finish(trigger("vm-llm"))
        assert steps["ask"]["output"]["text"] == "mock says hi", steps
        machine.succeed("grep chat/completions /tmp/mock.log | grep -q 'Bearer mock-key'")

    with subtest("an agent step gets its credential and reports a session"):
        steps = finish(trigger("vm-agent"))
        assert steps["work"]["output"]["session_id"] == "vm-session", steps
        assert steps["env"]["output"]["stdout"] == "key=sk-ant-vm-test", steps

    with subtest("a second run resumes the session_key's Claude session"):
        run = trigger("vm-agent")
        steps = finish(run)
        runlog = machine.succeed(f"curl -fsS {auth} {api}/runs/{run}/log")
        assert "resuming claude session vm-session" in runlog, runlog
        assert "starting a fresh one" not in runlog, runlog
        machine.succeed(f"test -e /var/lib/foreman/workspaces/{run}/claude-resumed")

    with subtest("HMAC webhook"):
        body = '{"n": 42}'
        sig = machine.succeed(f"printf '%s' '{body}' | openssl dgst -sha256 -hmac whsecret -r | cut -d' ' -f1").strip()
        out = json.loads(machine.succeed(
            f"curl -fsS -H 'X-Forgejo-Signature: {sig}' -H 'X-Forgejo-Event: push' -H 'X-Forgejo-Delivery: d1' -d '{body}' http://127.0.0.1:8470/hooks/hooky"
        ))
        assert out["outcome"] == "started", out
        assert finish(out["run_id"])["n"]["output"] == 42
        machine.fail(f"curl -fsS -H 'X-Forgejo-Signature: {'0'*64}' -d '{body}' http://127.0.0.1:8470/hooks/hooky")

    with subtest("approval: ntfy is notified, the host resolves it"):
        run = trigger("vm-gated")
        machine.wait_until_succeeds("grep -q 'VM approval' /tmp/mock.log")
        machine.succeed("grep '^/ntfy' /tmp/mock.log | grep -q 'vm-topic'")
        approval = machine.wait_until_succeeds("sudo -u foreman foreman approvals | grep vm-gated | cut -d' ' -f1").strip()
        machine.succeed(f"sudo -u foreman foreman approve {approval} --action go")
        assert finish(run)["after"]["status"] == "completed"

    with subtest("a worker restart mid-step is survived by the retry"):
        run = trigger("vm-slow")
        machine.wait_until_succeeds(f"curl -fsS {auth} {api}/runs/{run} | jq -e '.steps[0].status == \"running\"'")
        machine.succeed("sleep 2")
        machine.systemctl("restart foreman-worker.service")
        steps = finish(run, timeout=180)
        assert steps["s"]["attempt"] >= 2, steps
        assert steps["s"]["output"]["stdout"] == "survived", steps

    with subtest("containers still start after a worker restart"):
        # Regression: Podman's pause process outlived the old worker's
        # namespace (and its deleted PrivateTmp), so pasta failed to start.
        steps = finish(trigger("vm-podman"), timeout=180)
        assert steps["inside"]["output"]["stdout"].startswith("in-a-container"), steps

    with subtest("foreman serves its JWT issuer metadata"):
        d = json.loads(machine.succeed("curl -fsS http://127.0.0.1:8470/.well-known/openid-configuration"))
        assert d["jwks_uri"].endswith("/.well-known/jwks.json"), d
        k = json.loads(machine.succeed("curl -fsS http://127.0.0.1:8470/.well-known/jwks.json"))
        assert k["keys"][0]["alg"] == "RS256", k
        machine.succeed("test \"$(stat -c %a /var/lib/foreman/issuer/signing-key.pem)\" = 600")

    with subtest("backup and health check"):
        machine.succeed("systemctl start foreman-db-backup.service")
        # The newest dump (the timer may have produced one too).
        print(machine.succeed("ls -la --time-style=full-iso /var/backup/foreman"))
        listing = machine.succeed("pg_restore --list \"$(ls -t /var/backup/foreman/foreman-*.dump | head -n1)\" 2>&1")
        assert "TABLE public runs" in listing, listing
        machine.succeed("systemctl start check-foreman.service")
  '';
}
