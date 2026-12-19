//! Worker step kinds against fakes: scripted `claude`/`codex` binaries, a
//! local bare git repo, and an in-process mock of Forgejo, ntfy and an
//! OpenAI-compatible LLM endpoint.

mod common;

use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

use axum::extract::{Path, State};
use axum::routing::{get, patch, post};
use axum::{Json, Router};
use serde_json::{Value, json};

#[derive(Clone, Default)]
struct Mock {
    calls: Arc<Mutex<Vec<(String, Value)>>>,
    prs: Arc<Mutex<Vec<Value>>>,
    comments: Arc<Mutex<Vec<Value>>>,
}

impl Mock {
    fn record(&self, what: &str, body: Value) {
        self.calls.lock().unwrap().push((what.to_owned(), body));
    }
    fn calls(&self, what: &str) -> Vec<Value> {
        self.calls.lock().unwrap().iter().filter(|(w, _)| w == what).map(|(_, b)| b.clone()).collect()
    }
}

async fn serve_mock() -> (SocketAddr, Mock) {
    let mock = Mock::default();
    let app = Router::new()
        .route("/ntfy", post(|State(m): State<Mock>, Json(b): Json<Value>| async move { m.record("ntfy", b); Json(json!({"id": "x"})) }))
        .route(
            "/v1/chat/completions",
            post(|State(m): State<Mock>, Json(b): Json<Value>| async move {
                let system = b["messages"][0]["content"].as_str().unwrap_or_default().to_owned();
                m.record("llm", b);
                let content = if system.contains("labels") {
                    "Category: hash_mismatch."
                } else if system.contains("JSON Schema") {
                    "```json\n{\"name\": \"romeo\", \"cores\": 32}\n```"
                } else {
                    "hello from the mock model"
                };
                Json(json!({
                    "id": "c1", "object": "chat.completion", "created": 0, "model": "mock",
                    "choices": [{"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": content}}],
                    "usage": {"prompt_tokens": 3, "completion_tokens": 5, "total_tokens": 8}
                }))
            }),
        )
        .route(
            "/api/v1/repos/{o}/{r}/pulls",
            get(|State(m): State<Mock>| async move { Json(Value::Array(m.prs.lock().unwrap().clone())) }).post(
                |State(m): State<Mock>, Json(b): Json<Value>| async move {
                    m.record("pr.create", b.clone());
                    let pr = json!({"number": 7, "html_url": "http://forge/pr/7", "head": {"ref": b["head"]}, "title": b["title"]});
                    m.prs.lock().unwrap().push(pr.clone());
                    Json(pr)
                },
            ),
        )
        .route(
            "/api/v1/repos/{o}/{r}/pulls/{n}",
            patch(|State(m): State<Mock>, Json(b): Json<Value>| async move {
                m.record("pr.update", b);
                Json(json!({"number": 7, "html_url": "http://forge/pr/7"}))
            })
            .get(|| async { Json(json!({"number": 7, "merge_commit_sha": "deadbeef"})) }),
        )
        .route(
            "/api/v1/repos/{o}/{r}/pulls/{n}/files",
            get(|| async { Json(json!([{"filename": "flake.lock", "additions": 10, "deletions": 4}, {"filename": "overlays/bumps/x.nix", "additions": 1, "deletions": 0}])) }),
        )
        .route(
            "/api/v1/repos/{o}/{r}/pulls/{n}/merge",
            post(|State(m): State<Mock>, Json(b): Json<Value>| async move { m.record("pr.merge", b); Json(Value::Null) }),
        )
        .route(
            "/api/v1/repos/{o}/{r}/issues/{n}/comments",
            get(|State(m): State<Mock>| async move { Json(Value::Array(m.comments.lock().unwrap().clone())) }).post(
                |State(m): State<Mock>, headers: axum::http::HeaderMap, Json(b): Json<Value>| async move {
                    let c = json!({"id": 99, "body": b["body"], "html_url": "http://forge/c/99"});
                    m.comments.lock().unwrap().push(c.clone());
                    let auth = headers.get("authorization").and_then(|v| v.to_str().ok()).unwrap_or_default().to_owned();
                    m.record("auth", json!(auth));
                    m.record("comment.create", b);
                    Json(c)
                },
            ),
        )
        .route(
            "/api/v1/repos/{o}/{r}/issues/comments/{id}",
            patch(|State(m): State<Mock>, Path((_, _, id)): Path<(String, String, u64)>, Json(b): Json<Value>| async move {
                m.record("comment.update", json!({"id": id, "body": b["body"]}));
                Json(json!({"id": id, "html_url": "http://forge/c/99"}))
            }),
        )
        .with_state(mock.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (addr, mock)
}

fn connections(dir: &std::path::Path, addr: SocketAddr) -> Value {
    std::fs::write(dir.join("token"), "secret-token\n").unwrap();
    let tok = dir.join("token").display().to_string();
    json!({
        "forge": {"kind": "forgejo", "url": format!("http://{addr}"), "token_file": tok},
        "ntfy": {"kind": "ntfy", "url": format!("http://{addr}/ntfy/alerts")},
        "mock": {"kind": "openai_compat", "url": format!("http://{addr}/v1/"), "token_file": tok},
        "broken": {"kind": "openai_compat", "url": "http://127.0.0.1:9/v1/", "token_file": tok},
        "anthropic": {"kind": "anthropic", "token_file": tok},
        "openai": {"kind": "openai", "token_file": tok},
    })
}

#[tokio::test(flavor = "multi_thread")]
async fn forge_notify_and_llm_steps() {
    let (addr, mock) = serve_mock().await;
    let h = harness!(|dir, cfg| {
        cfg.connections = serde_json::from_value(connections(dir, addr)).unwrap();
    });
    h.register(
        r#"
name: integrations
steps:
  - {id: pr, kind: forge.open_pr, with: {repo: o/r, head: "foreman/fix", title: "fix it", body: "b"}}
  - {id: pr_again, kind: forge.open_pr, needs: [pr], with: {repo: o/r, head: "foreman/fix", title: "fix it v2"}}
  - {id: merge, kind: forge.merge_pr, needs: [pr_again], with: {repo: o/r, pr: "{{ steps.pr.output.number }}"}}
  - {id: c1, kind: forge.comment, needs: [merge], with: {repo: o/r, issue: 7, body: "working", key: status}}
  - {id: c2, kind: forge.comment, needs: [c1], with: {repo: o/r, issue: 7, body: "done", key: status}}
  - {id: tell, kind: notify.ntfy, needs: [c2], with: {message: "merged {{ steps.merge.output.merge_sha }}", title: t}}
  - {id: say, kind: llm.complete, with: {provider: [broken/x, mock/gpt], prompt: "hi"}}
  - {id: cls, kind: llm.classify, with: {provider: mock/gpt, input: "log", labels: [option_renamed, hash_mismatch, unknown]}}
  - id: ext
    kind: llm.extract
    with: {provider: mock/gpt, prompt: "romeo has 32 cores", schema: {type: object, required: [name, cores]}}
"#,
    )
    .await;
    let run = h.start("integrations", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let s = h.steps(run).await;
    assert_eq!(s["pr"]["output"]["number"], 7);
    assert_eq!(s["pr"]["output"]["created"], true);
    assert_eq!(s["pr"]["output"]["lines_changed"], 15);
    assert_eq!(s["pr"]["output"]["files"], json!(["flake.lock", "overlays/bumps/x.nix"]));
    assert_eq!(s["pr_again"]["output"]["created"], false, "same head updates the open PR");
    assert_eq!(mock.calls("pr.create").len(), 1);
    assert_eq!(s["merge"]["output"]["merge_sha"], "deadbeef");
    assert_eq!(mock.calls("pr.merge")[0]["Do"], "merge");
    assert_eq!(s["c2"]["output"]["updated"], true, "keyed comment is edited, not duplicated");
    assert_eq!(mock.calls("comment.create").len(), 1);
    assert_eq!(mock.calls("ntfy")[0]["message"], "merged deadbeef");
    assert_eq!(mock.calls("ntfy")[0]["topic"], "alerts");
    assert_eq!(s["say"]["output"]["text"], "hello from the mock model");
    assert_eq!(s["say"]["output"]["model"], "mock/gpt", "fell back past the broken provider");
    assert_eq!(s["cls"]["output"]["label"], "hash_mismatch");
    assert_eq!(s["ext"]["output"]["value"], json!({"name": "romeo", "cores": 32}));
    h.shutdown().await;
}

/// A fake `claude`: first invocation starts session sess-1 and crashes;
/// with `--resume sess-1` it finishes with structured output. Every
/// invocation's argv lands in $WORKSPACE/claude-calls.
const FAKE_CLAUDE: &str = r#"
printf '%s\n' "$*" >> "$WORKSPACE/claude-calls"
prompt=$(cat)
printf '%s\n' "$prompt" >> "$WORKSPACE/claude-prompts"
if [[ " $* " == *" --resume sess-1 "* ]]; then
  echo '{"type":"system","subtype":"init","session_id":"sess-1","model":"fake","mcp_servers":[{"name":"foreman","status":"connected"}]}'
  echo '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file":"flake.nix"}}]}}'
  echo '{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}'
  echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Fixed it."}]}}'
  echo '{"type":"result","subtype":"success","is_error":false,"result":"Fixed it.","session_id":"sess-1","total_cost_usd":0.25,"num_turns":3,"structured_output":{"root_cause":"renamed option","confidence":"high"}}'
  exit 0
fi
echo '{"type":"system","subtype":"init","session_id":"sess-1","model":"fake"}'
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Looking..."}]}}'
sleep 0.5
exit 1
"#;

const FAKE_CODEX: &str = r#"
printf '%s\n' "$*" >> "$WORKSPACE/codex-calls"
if [[ " $* " == *model_providers* ]]; then test -n "${FOREMAN_CODEX_KEY:-}" && test -z "${OPENAI_BASE_URL:-}"; fi
echo '{"type":"thread.started","thread_id":"thread-9"}'
echo '{"type":"item.completed","item":{"type":"command_execution","command":"nix flake check","exit_code":0}}'
echo '{"type":"item.completed","item":{"type":"agent_message","text":"{\"ok\": true}"}}'
echo '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":3}}'
"#;

#[tokio::test(flavor = "multi_thread")]
async fn claude_driver_resumes_after_crash_and_by_session_key() {
    let h = harness!(|dir, cfg| {
        std::fs::write(dir.join("key"), "sk-test").unwrap();
        cfg.connections = serde_json::from_value(json!({"anthropic": {"kind": "anthropic", "token_file": dir.join("key")}})).unwrap();
    });
    h.script("claude", FAKE_CLAUDE);
    h.register(
        r#"
name: agentic
steps:
  - id: fix
    kind: agent.run
    retry: {max_attempts: 2, backoff: 100ms}
    with:
      prompt: "fix the flake for {{ input.host }}"
      session_key: "fix/{{ input.key }}"
      budget_usd: 5
      output_schema: {type: object, required: [root_cause]}
"#,
    )
    .await;
    let run = h.start("agentic", json!({"host": "romeo", "key": "a"})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let out = h.step(run, "fix").await;
    assert_eq!(out["attempt"], 2);
    assert_eq!(out["output"]["session_id"], "sess-1");
    assert_eq!(out["output"]["output"]["root_cause"], "renamed option");
    assert_eq!(out["output"]["cost_usd"], 0.25);
    let ws = h.dir.path().join("ws").join(run.to_string());
    let calls = std::fs::read_to_string(ws.join("claude-calls")).unwrap();
    let calls: Vec<&str> = calls.lines().collect();
    assert_eq!(calls.len(), 2);
    assert!(!calls[0].contains("--resume"));
    assert!(calls[0].contains("--bare"), "untrusted + API key runs --bare: {}", calls[0]);
    assert!(calls[0].contains("--max-budget-usd 5"), "{}", calls[0]);
    assert!(calls[0].contains("--json-schema"), "{}", calls[0]);
    assert!(calls[1].contains("--resume sess-1"), "retry resumes: {}", calls[1]);
    let prompts = std::fs::read_to_string(ws.join("claude-prompts")).unwrap();
    assert!(prompts.contains("You were interrupted"), "{prompts}");
    let log = h.log(run).await;
    assert!(log.contains("[fix:tool] Edit"), "{log}");
    assert!(log.contains("resuming claude session sess-1"), "{log}");
    let (sid, cost): (String, f64) = foreman_store::sqlx::query_as("SELECT session_id, total_cost_usd FROM agent_sessions WHERE key = 'fix/a'")
        .fetch_one(&h.pool)
        .await
        .unwrap();
    assert_eq!((sid.as_str(), cost), ("sess-1", 0.25));

    // A second run with the same session key resumes it straight away.
    let run2 = h.start("agentic", json!({"host": "romeo", "key": "a"})).await;
    assert_eq!(h.finish(run2).await, "succeeded", "{}", h.log(run2).await);
    let calls = std::fs::read_to_string(h.dir.path().join("ws").join(run2.to_string()).join("claude-calls")).unwrap();
    assert!(calls.lines().next().unwrap().contains("--resume sess-1"), "{calls}");
    assert_eq!(h.step(run2, "fix").await["attempt"], 1);
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn codex_driver_parses_events() {
    let h = harness!(|dir, cfg| {
        std::fs::write(dir.join("key"), "sk-test").unwrap();
        cfg.connections = serde_json::from_value(json!({
            "openai": {"kind": "openai", "token_file": dir.join("key")},
            "proxy": {"kind": "openai_compat", "url": "http://127.0.0.1:8317/v1/", "token_file": dir.join("key")}
        }))
        .unwrap();
    });
    h.script("codex", FAKE_CODEX);
    h.register("name: cx\nsteps:\n  - {id: a, kind: agent.run, with: {driver: codex, prompt: go, output_schema: {type: object}}}\n").await;
    let run = h.start("cx", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let out = h.step(run, "a").await["output"].clone();
    assert_eq!(out["session_id"], "thread-9");
    assert_eq!(out["output"], json!({"ok": true}));
    let calls = std::fs::read_to_string(h.dir.path().join("ws").join(run.to_string()).join("codex-calls")).unwrap();
    assert!(calls.contains("exec --json --skip-git-repo-check --sandbox workspace-write"), "{calls}");
    assert!(calls.contains("--output-schema"), "{calls}");
    assert!(h.log(run).await.contains("$ \"nix flake check\" (exit 0)") || h.log(run).await.contains("nix flake check"));
    assert!(!calls.contains("model_providers"), "no custom provider without a url: {calls}");

    // Through an OpenAI-compatible endpoint: a custom provider, not OPENAI_BASE_URL.
    h.register("name: cx2\nsteps:\n  - {id: a, kind: agent.run, with: {driver: codex, connection: proxy, prompt: go}}\n").await;
    let run = h.start("cx2", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let calls = std::fs::read_to_string(h.dir.path().join("ws").join(run.to_string()).join("codex-calls")).unwrap();
    for want in [
        "model_provider=\"foreman\"",
        "model_providers.foreman.base_url=\"http://127.0.0.1:8317/v1/\"",
        "model_providers.foreman.env_key=\"FOREMAN_CODEX_KEY\"",
        "model_providers.foreman.wire_api=\"responses\"",
    ] {
        assert!(calls.contains(want), "missing {want} in {calls}");
    }
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn git_checkout_commit_push_and_restore() {
    let h = harness!();
    // A bare "remote" with one commit on main.
    let remote = h.dir.path().join("remote.git");
    let seed = h.dir.path().join("seed");
    let sh = |cmd: &str, cwd: &std::path::Path| {
        let ok = std::process::Command::new("bash").arg("-c").arg(cmd).current_dir(cwd).status().unwrap().success();
        assert!(ok, "{cmd}");
    };
    std::fs::create_dir_all(&seed).unwrap();
    sh(&format!("git init -q --bare -b main {}", remote.display()), h.dir.path());
    sh(
        &format!("git init -q -b main && echo one > a.txt && git add . && git -c user.name=t -c user.email=t@t commit -q -m init && git push -q {} main", remote.display()),
        &seed,
    );
    h.register(&format!(
        r#"
name: gitflow
steps:
  - {{id: co, kind: git.checkout, with: {{repo: "file://{remote}", ref: main, branch: foreman/work}}}}
  - {{id: edit, kind: shell.run, needs: [co], with: {{cmd: "echo two >> repo/a.txt && echo new > repo/b.txt"}}}}
  - {{id: push, kind: git.commit_push, needs: [edit], with: {{message: "agent work"}}}}
  - {{id: nothing, kind: git.commit_push, needs: [push], with: {{message: "no-op"}}}}
"#,
        remote = remote.display()
    ))
    .await;
    let run = h.start("gitflow", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let s = h.steps(run).await;
    assert_eq!(s["co"]["output"]["branch"], "foreman/work");
    assert_eq!(s["co"]["output"]["restored"], "false");
    assert_eq!(s["push"]["output"]["changed"], true);
    assert_eq!(s["push"]["output"]["files"], json!(["a.txt", "b.txt"]));
    assert_eq!(s["nothing"]["output"]["changed"], false);
    let branch = std::process::Command::new("git").args(["--git-dir", &remote.display().to_string(), "log", "--format=%s", "foreman/work"]).output().unwrap();
    assert!(String::from_utf8_lossy(&branch.stdout).contains("agent work"));

    // A fresh run (fresh workspace) picks the pushed branch back up.
    h.register(&format!(
        "name: restore\nsteps:\n  - {{id: co, kind: git.checkout, with: {{repo: \"file://{}\", branch: foreman/work}}}}\n  - {{id: cat, kind: shell.run, needs: [co], with: {{cmd: \"cat repo/b.txt\"}}}}\n",
        remote.display()
    ))
    .await;
    let run = h.start("restore", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    assert_eq!(h.step(run, "co").await["output"]["restored"], "remote");
    assert_eq!(h.step(run, "cat").await["output"]["stdout"], "new");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn shell_parse_outputs_and_allow_failure() {
    let h = harness!();
    h.register(
        r#"
name: parse
steps:
  - id: s
    kind: shell.run
    with:
      cmd: "printf 'romeo-2\nwhiskey-1\n' > failed.txt; echo '{\"a\": 1}' > out.json; echo done; exit 4"
      allow_failure: true
      parse: {hosts: "lines:failed.txt", data: "json:out.json", last: "tail:1"}
  - {id: branch, kind: noop, needs: [s], if: "steps.s.output.exit_code != 0 && size(steps.s.output.hosts) == 2"}
"#,
    )
    .await;
    let run = h.start("parse", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let s = h.steps(run).await;
    assert_eq!(s["s"]["output"]["hosts"], json!(["romeo-2", "whiskey-1"]));
    assert_eq!(s["s"]["output"]["data"], json!({"a": 1}));
    assert_eq!(s["s"]["output"]["last"], "done");
    assert_eq!(s["branch"]["status"], "completed");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn forge_steps_authenticate_with_minted_jwts() {
    let (addr, mock) = serve_mock().await;
    let key_file = std::sync::Arc::new(std::sync::Mutex::new(std::path::PathBuf::new()));
    let kf = key_file.clone();
    let h = harness!(move |dir, cfg| {
        cfg.base_url = Some("https://foreman.example".into());
        let ic: foreman_worker::issuer::IssuerConfig = serde_json::from_value(json!({"key_file": dir.join("issuer/key.pem"), "ttl": "2m"})).unwrap();
        // The server creates the key; workers only read it.
        foreman_worker::issuer::Issuer::load(&ic, "https://foreman.example").unwrap();
        cfg.issuer = Some(ic);
        *kf.lock().unwrap() = dir.join("issuer/key.pem");
        cfg.connections = serde_json::from_value(json!({
            "forge": {"kind": "forgejo", "url": format!("http://{addr}"), "audience": "aud-xyz"}
        }))
        .unwrap();
    });
    h.register("name: jwt\nsteps:\n  - {id: c, kind: forge.comment, with: {repo: o/r, issue: 1, body: hi}}\n").await;
    let run = h.start("jwt", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let auth = mock.calls("auth");
    let token = auth[0].as_str().unwrap().strip_prefix("Bearer ").expect("bearer JWT").to_owned();

    // Verify it exactly as Forgejo would: against the issuer's JWKS.
    let cfg = foreman_worker::issuer::IssuerConfig { key_file: key_file.lock().unwrap().clone(), ttl: "2m".into() };
    let issuer = foreman_worker::issuer::Issuer::load(&cfg, "https://foreman.example").unwrap();
    let jwks: jsonwebtoken::jwk::JwkSet = serde_json::from_value(issuer.jwks()).unwrap();
    let kid = jsonwebtoken::decode_header(&token).unwrap().kid.unwrap();
    let mut v = jsonwebtoken::Validation::new(jsonwebtoken::Algorithm::RS256);
    v.set_audience(&["aud-xyz"]);
    v.set_issuer(&["https://foreman.example"]);
    let claims = jsonwebtoken::decode::<Value>(&token, &jsonwebtoken::DecodingKey::from_jwk(jwks.find(&kid).unwrap()).unwrap(), &v).unwrap().claims;
    assert_eq!(claims["workflow"], "jwt");
    assert_eq!(claims["repository"], "o/r");
    assert_eq!(claims["run_id"], run.to_string());
    assert_eq!(claims["step_id"], "c");
    h.shutdown().await;
}

/// A Codex that keeps sessions under $HOME like the real one, and refuses to
/// resume one it can't find.
const STATEFUL_CODEX: &str = r#"
printf '%s\n' "$*" >> "$WORKSPACE/codex-calls"
args=" $* "
if [[ "$args" == *" resume "* ]]; then
  id=$(sed -E 's/.* resume ([^ ]+).*/\1/' <<<"$args")
  if [ ! -f "$HOME/.codex/sessions/$id" ]; then
    echo "Error: thread/resume: thread/resume failed: no rollout found for thread id $id (code -32600)" >&2
    exit 1
  fi
else
  id="thread-$RANDOM$RANDOM"
  mkdir -p "$HOME/.codex/sessions"
  touch "$HOME/.codex/sessions/$id"
fi
echo "{\"type\":\"thread.started\",\"thread_id\":\"$id\"}"
echo '{"type":"item.completed","item":{"type":"agent_message","text":"ok"}}'
echo '{"type":"turn.completed"}'
"#;

// Current Claude Code on a --resume it can't find: "No conversation found"
// on stderr *and* an error result event (turns 0), then exit 1.
const CLAUDE_GONE_SESSION: &str = r#"
cat >/dev/null
if [[ " $* " == *" --resume "* ]]; then
  echo "No conversation found with session ID: gone" >&2
  echo '{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"total_cost_usd":0,"session_id":"other"}'
  exit 1
fi
echo '{"type":"system","subtype":"init","session_id":"fresh","model":"fake"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"fresh","total_cost_usd":0.01,"num_turns":1}'
"#;

#[tokio::test(flavor = "multi_thread")]
async fn claude_error_result_on_missing_session_falls_back_to_fresh() {
    let h = harness!(|dir, cfg| {
        std::fs::write(dir.join("key"), "sk-test").unwrap();
        cfg.connections = serde_json::from_value(json!({"anthropic": {"kind": "anthropic", "token_file": dir.join("key")}})).unwrap();
    });
    h.script("claude", CLAUDE_GONE_SESSION);
    h.register("name: gone\nsteps:\n  - {id: a, kind: agent.run, with: {prompt: go, session_key: k, foreman_tools: false}}\n").await;
    sqlx::query("INSERT INTO agent_sessions (key, driver, session_id) VALUES ('k', 'claude', 'gone')").execute(&h.pool).await.unwrap();
    let r = h.start("gone", json!({})).await;
    assert_eq!(h.finish(r).await, "succeeded", "{}", h.log(r).await);
    assert!(h.log(r).await.contains("starting a fresh one"), "{}", h.log(r).await);
    assert_eq!(h.step(r, "a").await["output"]["session_id"], "fresh");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn session_key_resumes_across_runs_and_falls_back_when_gone() {
    let h = harness!(|dir, cfg| {
        std::fs::write(dir.join("key"), "sk").unwrap();
        cfg.connections = serde_json::from_value(json!({"openai": {"kind": "openai", "token_file": dir.join("key")}})).unwrap();
    });
    h.script("codex", STATEFUL_CODEX);
    h.register("name: sess\nsteps:\n  - {id: a, kind: agent.run, with: {driver: codex, prompt: go, session_key: shared, foreman_tools: false}}\n").await;
    let calls = |run: uuid::Uuid| std::fs::read_to_string(h.dir.path().join("ws").join(run.to_string()).join("codex-calls")).unwrap();

    let r1 = h.start("sess", json!({})).await;
    assert_eq!(h.finish(r1).await, "succeeded", "{}", h.log(r1).await);
    let id1 = h.step(r1, "a").await["output"]["session_id"].as_str().unwrap().to_owned();

    // A new run (new workspace, new HOME) resumes the same session.
    let r2 = h.start("sess", json!({})).await;
    assert_eq!(h.finish(r2).await, "succeeded", "{}", h.log(r2).await);
    assert!(calls(r2).contains(&format!("resume {id1}")), "{}", calls(r2));
    assert_eq!(h.step(r2, "a").await["output"]["session_id"], id1);

    // With the earlier workspaces gone, the resume can't work: a fresh session.
    for r in [r1, r2] {
        std::fs::remove_dir_all(h.dir.path().join("ws").join(r.to_string())).unwrap();
    }
    let r3 = h.start("sess", json!({})).await;
    assert_eq!(h.finish(r3).await, "succeeded", "{}", h.log(r3).await);
    assert!(h.log(r3).await.contains("starting a fresh one"), "{}", h.log(r3).await);
    assert_ne!(h.step(r3, "a").await["output"]["session_id"], id1);
    h.shutdown().await;
}
