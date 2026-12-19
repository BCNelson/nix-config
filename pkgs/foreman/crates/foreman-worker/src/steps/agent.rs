//! `agent.run`: drive Claude Code (`claude -p`, stream-json) or Codex
//! (`codex exec --json`) headlessly in the step's environment.
//!
//! with:
//!   driver: claude | codex | generic         (default claude)
//!   prompt: string                            (required)
//!   session_key: string   resume the same agent session across loop-backs
//!   permission_mode: claude --permission-mode (default acceptEdits)
//!   sandbox: codex --sandbox                  (default workspace-write)
//!   model, budget_usd, output_schema, append_system_prompt, allowed_tools
//!   trust: repo | untrusted (default untrusted: no project hooks/settings/MCP)
//!   connection: credential connection (default: first anthropic/openai one)
//!   cwd: subdirectory of the workspace to run in
//!   mcp_servers: {name: {type, url, headers} | {command, args}} extra servers
//!   foreman_tools: bool  expose this run's foreman MCP tools (default true)
//!   command: [argv...]  (generic driver)
//! output: {session_id, result, output, cost_usd, turns, is_error}
//!
//! Durability: the driver's session id is saved the moment the CLI reports
//! it (checkpoint + agent_sessions). A retry after a worker death, or a
//! loop-back re-entering this step with the same session_key, resumes that
//! session instead of starting over.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use crate::ctx::{StepCtx, StepError, StepResult, str_field};
use crate::sandbox::{self, Spec};
use crate::steps::shell::{env_vars, environment_of};

#[derive(Default)]
struct Stream {
    session_id: Option<String>,
    result: Option<String>,
    last_text: Option<String>,
    cost_usd: f64,
    turns: Option<u64>,
    is_error: bool,
    structured: Option<Value>,
    error: Option<String>,
}

fn summarize(v: &Value, n: usize) -> String {
    let s = match v {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    };
    let s = s.replace('\n', " ");
    if s.chars().count() > n { format!("{}…", s.chars().take(n).collect::<String>()) } else { s }
}

/// Handle one line of `claude -p --output-format stream-json`.
fn claude_event(ctx: &StepCtx, st: &mut Stream, line: &str) -> Option<String> {
    let Ok(ev) = serde_json::from_str::<Value>(line) else {
        ctx.log("agent", line.to_owned());
        return None;
    };
    match ev.get("type").and_then(Value::as_str) {
        Some("system") if ev.get("subtype").and_then(Value::as_str) == Some("init") => {
            let id = ev.get("session_id").and_then(Value::as_str).map(str::to_owned);
            let model = ev.get("model").and_then(Value::as_str).unwrap_or("?");
            ctx.log("agent", format!("session {} (model {model})", id.as_deref().unwrap_or("?")));
            if let Some(servers) = ev.get("mcp_servers").and_then(Value::as_array) {
                for s in servers {
                    let name = s.get("name").and_then(Value::as_str).unwrap_or("?");
                    let status = s.get("status").and_then(Value::as_str).unwrap_or("?");
                    ctx.log("agent", format!("mcp {name}: {status}"));
                }
            }
            if st.session_id.is_none() {
                st.session_id = id.clone();
                return id; // new session id to persist
            }
        }
        Some("assistant") => {
            for block in ev.pointer("/message/content").and_then(Value::as_array).into_iter().flatten() {
                match block.get("type").and_then(Value::as_str) {
                    Some("text") => {
                        let t = block.get("text").and_then(Value::as_str).unwrap_or_default();
                        st.last_text = Some(t.to_owned());
                        ctx.log("agent", t.to_owned());
                    }
                    Some("tool_use") => {
                        let name = block.get("name").and_then(Value::as_str).unwrap_or("?");
                        ctx.log("tool", format!("{name} {}", summarize(block.get("input").unwrap_or(&Value::Null), 300)));
                    }
                    _ => {}
                }
            }
        }
        Some("user") => {
            for block in ev.pointer("/message/content").and_then(Value::as_array).into_iter().flatten() {
                if block.get("type").and_then(Value::as_str) == Some("tool_result") {
                    let err = block.get("is_error").and_then(Value::as_bool).unwrap_or(false);
                    ctx.log("tool", format!("{} {}", if err { "error:" } else { "->" }, summarize(block.get("content").unwrap_or(&Value::Null), 200)));
                }
            }
        }
        Some("result") => {
            st.result = ev.get("result").and_then(Value::as_str).map(str::to_owned);
            st.cost_usd = ev.get("total_cost_usd").and_then(Value::as_f64).unwrap_or(0.0);
            st.turns = ev.get("num_turns").and_then(Value::as_u64);
            st.is_error = ev.get("is_error").and_then(Value::as_bool).unwrap_or(false);
            st.structured = ev.get("structured_output").cloned().filter(|v| !v.is_null());
            if st.is_error {
                st.error = Some(ev.get("subtype").and_then(Value::as_str).unwrap_or("error").to_owned());
            }
            if st.session_id.is_none() {
                st.session_id = ev.get("session_id").and_then(Value::as_str).map(str::to_owned);
            }
            ctx.log("agent", format!("result: {} turns, ${:.4}", st.turns.unwrap_or(0), st.cost_usd));
        }
        _ => {}
    }
    None
}

/// Handle one line of `codex exec --json`.
fn codex_event(ctx: &StepCtx, st: &mut Stream, line: &str) -> Option<String> {
    let Ok(ev) = serde_json::from_str::<Value>(line) else {
        ctx.log("agent", line.to_owned());
        return None;
    };
    match ev.get("type").and_then(Value::as_str) {
        Some("thread.started") => {
            let id = ev.get("thread_id").and_then(Value::as_str).map(str::to_owned);
            ctx.log("agent", format!("thread {}", id.as_deref().unwrap_or("?")));
            if st.session_id.is_none() {
                st.session_id = id.clone();
                return id;
            }
        }
        Some("item.completed") => {
            let item = ev.get("item").unwrap_or(&Value::Null);
            match item.get("type").and_then(Value::as_str) {
                Some("agent_message") => {
                    let t = item.get("text").and_then(Value::as_str).unwrap_or_default();
                    st.last_text = Some(t.to_owned());
                    ctx.log("agent", t.to_owned());
                }
                Some("command_execution") => ctx.log(
                    "tool",
                    format!(
                        "$ {} (exit {})",
                        summarize(item.get("command").unwrap_or(&Value::Null), 300),
                        item.get("exit_code").map_or_else(|| "?".into(), Value::to_string)
                    ),
                ),
                Some("file_change") => ctx.log("tool", format!("edit {}", summarize(item.get("changes").unwrap_or(&Value::Null), 300))),
                Some("mcp_tool_call") => ctx.log("tool", format!("mcp {}", summarize(item.get("tool").unwrap_or(&Value::Null), 100))),
                Some(other) => ctx.log("agent", format!("[{other}]")),
                None => {}
            }
        }
        Some("turn.completed") => {
            st.turns = Some(st.turns.unwrap_or(0) + 1);
            if let Some(u) = ev.get("usage") {
                ctx.log("agent", format!("turn completed (usage {})", summarize(u, 200)));
            }
        }
        Some("turn.failed") | Some("error") => {
            st.is_error = true;
            let msg = ev.pointer("/error/message").or_else(|| ev.get("message")).map_or_else(|| line.to_owned(), |m| summarize(m, 500));
            ctx.log("agent", format!("error: {msg}"));
            st.error = Some(msg);
        }
        _ => {}
    }
    None
}

async fn persist_session(ctx: &StepCtx, key: Option<&str>, driver: &str, id: &str) {
    if let Err(e) = ctx.checkpoint_put("agent_session", &json!({ "driver": driver, "session_id": id })).await {
        tracing::warn!(error = %e.message, "saving session checkpoint failed");
    }
    if let Some(key) = key {
        let r = sqlx::query(
            "INSERT INTO agent_sessions (key, driver, session_id, run_id) VALUES ($1, $2, $3, $4)
             ON CONFLICT (key) DO UPDATE SET session_id = EXCLUDED.session_id, driver = EXCLUDED.driver, run_id = EXCLUDED.run_id, updated_at = now()",
        )
        .bind(key)
        .bind(driver)
        .bind(id)
        .bind(ctx.task.run_id)
        .execute(ctx.pool())
        .await;
        if let Err(e) = r {
            tracing::warn!(error = %e, "saving agent session failed");
        }
    }
}

/// A session to resume: this step's own checkpoint (retry after a crash)
/// wins over the session_key's last session (loop-back / follow-up).
/// A session to resume: (id, from this step's own checkpoint, the run that
/// last used it).
type Resume = (String, bool, Option<uuid::Uuid>);

async fn find_session(ctx: &StepCtx, key: Option<&str>, driver: &str) -> Result<Option<Resume>, StepError> {
    if let Some(cp) = ctx.checkpoint_get("agent_session").await?
        && cp.get("driver").and_then(Value::as_str) == Some(driver)
        && let Some(id) = cp.get("session_id").and_then(Value::as_str)
    {
        return Ok(Some((id.to_owned(), true, Some(ctx.task.run_id))));
    }
    if let Some(key) = key {
        let row: Option<(String, Option<String>, Option<uuid::Uuid>)> =
            sqlx::query_as("SELECT driver, session_id, run_id FROM agent_sessions WHERE key = $1")
                .bind(key)
                .fetch_optional(ctx.pool())
                .await?;
        if let Some((d, Some(id), prev_run)) = row
            && d == driver
        {
            return Ok(Some((id, false, prev_run)));
        }
    }
    Ok(None)
}

/// The CLIs keep their transcripts under HOME, which is per run: bring the
/// previous run's agent state over so a session_key resume can find it.
/// Claude Code also files transcripts by working directory, so the session
/// file is copied to the new directory's project folder too. Best effort: a
/// failed resume falls back to a fresh session anyway.
async fn carry_over_session(ctx: &StepCtx, prev_run: uuid::Uuid, home: &std::path::Path, cwd_seen: &std::path::Path, session: &str) {
    let prev_home = ctx.config().worker.workspaces_dir.join(prev_run.to_string()).join(".home");
    for dir in [".codex", ".claude"] {
        let src = prev_home.join(dir);
        if tokio::fs::metadata(&src).await.is_err() {
            continue;
        }
        let dst = home.join(dir);
        let _ = tokio::fs::create_dir_all(&dst).await;
        let _ = tokio::process::Command::new("cp").arg("-a").arg(format!("{}/.", src.display())).arg(&dst).status().await;
    }
    let projects = home.join(".claude/projects");
    let encoded: String = cwd_seen.display().to_string().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    if let Ok(mut dirs) = tokio::fs::read_dir(&projects).await {
        while let Ok(Some(d)) = dirs.next_entry().await {
            let f = d.path().join(format!("{session}.jsonl"));
            if tokio::fs::metadata(&f).await.is_ok() {
                let target = projects.join(&encoded);
                let _ = tokio::fs::create_dir_all(&target).await;
                let _ = tokio::fs::copy(&f, target.join(format!("{session}.jsonl"))).await;
                break;
            }
        }
    }
}

/// Did the CLI fail because the session to resume doesn't exist (on this
/// worker, or any more)?
fn resume_not_found(e: &StepError) -> bool {
    let m = e.message.to_lowercase();
    m.contains("no rollout found") || m.contains("no conversation found") || m.contains("thread/resume failed") || m.contains("session not found")
}

/// Exclusive use of a session key: one live runner per key.
async fn lock_session(ctx: &StepCtx, key: &str, driver: &str) -> Result<(), StepError> {
    let owner = format!("task:{}", ctx.task.id);
    let got: Option<String> = sqlx::query_scalar(
        "INSERT INTO agent_sessions (key, driver, lock_owner, lock_until) VALUES ($1, $2, $3, now() + interval '2 minutes')
         ON CONFLICT (key) DO UPDATE SET lock_owner = EXCLUDED.lock_owner, lock_until = EXCLUDED.lock_until
           WHERE agent_sessions.lock_owner IS NULL OR agent_sessions.lock_until < now() OR agent_sessions.lock_owner = EXCLUDED.lock_owner
         RETURNING lock_owner",
    )
    .bind(key)
    .bind(driver)
    .bind(&owner)
    .fetch_optional(ctx.pool())
    .await?;
    if got.is_none() {
        return Err(StepError::retryable(format!("agent session `{key}` is in use by another step")));
    }
    let pool = ctx.pool().clone();
    let (key, cancel) = (key.to_owned(), ctx.cancel.clone());
    tokio::spawn(async move {
        loop {
            tokio::select! {
                () = cancel.cancelled() => break,
                () = tokio::time::sleep(std::time::Duration::from_secs(30)) => {
                    let _ = sqlx::query("UPDATE agent_sessions SET lock_until = now() + interval '2 minutes' WHERE key = $1 AND lock_owner = $2")
                        .bind(&key).bind(&owner).execute(&pool).await;
                }
            }
        }
        let _ = sqlx::query("UPDATE agent_sessions SET lock_owner = NULL, lock_until = NULL WHERE key = $1 AND lock_owner = $2")
            .bind(&key)
            .bind(&owner)
            .execute(&pool)
            .await;
    });
    Ok(())
}

/// Credentials for the driver, as env vars (or files written into HOME).
async fn credentials(ctx: &StepCtx, input: &Value, driver: &str, home: &std::path::Path) -> Result<(BTreeMap<String, String>, bool), StepError> {
    // (wire_api travels as a pseudo-variable the codex branch consumes.)
    let mut vars = BTreeMap::new();
    let default_kind = if driver == "codex" { "openai" } else { "anthropic" };
    let conn = match input.get("connection").and_then(Value::as_str) {
        Some(n) => Some(ctx.config().connection(n).map_err(StepError::fatal)?.clone()),
        None => ctx.config().connection_of_kind(default_kind).map(|(_, c)| c.clone()),
    };
    let mut subscription = false;
    if let Some(c) = conn {
        let secret = c.secret().map_err(|e| StepError::fatal(format!("reading agent credential: {e}")))?;
        let var = c.env.clone().unwrap_or_else(|| if driver == "codex" { "CODEX_API_KEY".into() } else { "ANTHROPIC_API_KEY".into() });
        match (var.as_str(), secret) {
            // Codex ChatGPT login: the credential file is auth.json.
            ("CODEX_AUTH_JSON", Some(s)) => {
                let dir = home.join(".codex");
                tokio::fs::create_dir_all(&dir).await.map_err(|e| StepError::retryable(e.to_string()))?;
                tokio::fs::write(dir.join("auth.json"), s).await.map_err(|e| StepError::retryable(e.to_string()))?;
                subscription = true;
            }
            (v, Some(s)) => {
                subscription = v == "CLAUDE_CODE_OAUTH_TOKEN";
                vars.insert(v.to_owned(), s);
            }
            _ => {}
        }
        if let Some(url) = &c.url {
            vars.insert(if driver == "codex" { "OPENAI_BASE_URL".into() } else { "ANTHROPIC_BASE_URL".into() }, url.clone());
        }
        if let Some(w) = &c.wire_api {
            vars.insert("FOREMAN_WIRE_API".into(), w.clone());
        }
    }
    Ok((vars, subscription))
}

/// MCP servers for the agent: the run's foreman gateway plus extras.
async fn mcp_servers(ctx: &StepCtx, input: &Value) -> Result<serde_json::Map<String, Value>, StepError> {
    let mut servers = input.get("mcp_servers").and_then(Value::as_object).cloned().unwrap_or_default();
    let want = input.get("foreman_tools").and_then(Value::as_bool).unwrap_or(true);
    if want && let Some(base) = &ctx.config().base_url {
        let scopes = vec![format!("run:{}:agent", ctx.task.run_id)];
        let expires = chrono::Utc::now() + chrono::Duration::hours(24);
        let (_, token) = foreman_store::create_token(ctx.pool(), &format!("run {} agent", ctx.task.run_id), &scopes, "worker", Some(expires)).await?;
        servers.insert(
            "foreman".into(),
            json!({ "type": "http", "url": format!("{}/agent-mcp/{}", base.trim_end_matches('/'), ctx.task.run_id), "headers": { "Authorization": format!("Bearer {token}") } }),
        );
    }
    Ok(servers)
}

pub async fn run(ctx: &StepCtx, input: Value) -> StepResult {
    match run_inner(ctx, &input, true).await {
        Err(e) if resume_not_found(&e) => {
            ctx.log("system", "the session to resume is gone; starting a fresh one");
            run_inner(ctx, &input, false).await
        }
        r => r,
    }
}

async fn run_inner(ctx: &StepCtx, input: &Value, allow_resume: bool) -> StepResult {
    let input = input.clone();
    let driver = input.get("driver").and_then(Value::as_str).unwrap_or("claude").to_owned();
    let prompt = str_field(&input, "prompt")?.to_owned();
    let key = input.get("session_key").and_then(Value::as_str).map(str::to_owned);
    let trust_repo = input.get("trust").and_then(Value::as_str) == Some("repo");
    let env_name = environment_of(ctx, &input);
    let ws = ctx.workspace().await?;
    let home = ws.join(".home");
    tokio::fs::create_dir_all(&home).await.map_err(|e| StepError::retryable(e.to_string()))?;
    let in_container = ctx.config().environment(&env_name).map_err(StepError::fatal)?.backend == crate::config::Backend::Podman;
    let ws_seen = if in_container { std::path::PathBuf::from("/workspace") } else { ws.clone() };

    if let Some(k) = &key {
        lock_session(ctx, k, &driver).await?;
    }
    let resume = if allow_resume { find_session(ctx, key.as_deref(), &driver).await? } else { None };
    let (mut vars, subscription) = credentials(ctx, &input, &driver, &home).await?;
    vars.extend(env_vars(&input));
    let servers = mcp_servers(ctx, &input).await?;
    let cwd_rel = input.get("cwd").and_then(Value::as_str).unwrap_or(".");

    // Prompt for a resumed session: the step's own crash-retry continues;
    // a loop-back sends the (re-rendered) prompt, which carries feedback.
    if let Some((id, _, Some(prev))) = &resume
        && *prev != ctx.task.run_id
    {
        let cwd_path = if cwd_rel == "." { ws_seen.clone() } else { ws_seen.join(cwd_rel) };
        carry_over_session(ctx, *prev, &home, &cwd_path, id).await;
    }
    let prompt = match &resume {
        Some((_, true, _)) => format!("You were interrupted. Continue the task where you left off.\n\nOriginal task:\n{prompt}"),
        _ => prompt,
    };

    let mut argv: Vec<String> = Vec::new();
    match driver.as_str() {
        "claude" => {
            argv.extend(["claude", "-p", "--output-format", "stream-json", "--verbose"].map(String::from));
            argv.extend(["--permission-mode".into(), input.get("permission_mode").and_then(Value::as_str).unwrap_or("acceptEdits").into()]);
            if !trust_repo {
                if subscription {
                    // --bare ignores CLAUDE_CODE_OAUTH_TOKEN, so isolate by
                    // hand: user settings only (HOME is the empty per-run
                    // dir), so the repo's hooks, settings and agents never load.
                    argv.extend(["--setting-sources".into(), "user".into()]);
                } else {
                    argv.push("--bare".into());
                }
            }
            if let Some((id, _, _)) = &resume {
                argv.extend(["--resume".into(), id.clone()]);
            }
            if let Some(m) = input.get("model").and_then(Value::as_str) {
                argv.extend(["--model".into(), m.into()]);
            }
            if let Some(b) = input.get("budget_usd").and_then(Value::as_f64) {
                argv.extend(["--max-budget-usd".into(), b.to_string()]);
            }
            if let Some(s) = input.get("output_schema") {
                argv.extend(["--json-schema".into(), s.to_string()]);
            }
            if let Some(a) = input.get("append_system_prompt").and_then(Value::as_str) {
                argv.extend(["--append-system-prompt".into(), a.into()]);
            }
            if let Some(tools) = input.get("allowed_tools").and_then(Value::as_array) {
                let t: Vec<&str> = tools.iter().filter_map(Value::as_str).collect();
                argv.extend(["--allowedTools".into(), t.join(",")]);
            }
            let cfg_path = home.join("foreman-mcp.json");
            tokio::fs::write(&cfg_path, json!({ "mcpServers": servers }).to_string()).await.map_err(|e| StepError::retryable(e.to_string()))?;
            let seen = if in_container { std::path::PathBuf::from("/workspace/.home/foreman-mcp.json") } else { cfg_path };
            argv.extend(["--strict-mcp-config".into(), "--mcp-config".into(), seen.display().to_string()]);
        }
        "codex" => {
            argv.extend(["codex", "exec", "--json", "--skip-git-repo-check"].map(String::from));
            // Codex ignores OPENAI_BASE_URL: another endpoint (a gateway, the
            // cli-proxy-api ChatGPT proxy, ...) needs a custom model provider,
            // with the key in a variable only that provider reads.
            let wire_api = vars.remove("FOREMAN_WIRE_API").unwrap_or_else(|| "responses".into());
            if let Some(url) = vars.remove("OPENAI_BASE_URL") {
                if let Some(key) = vars.remove("CODEX_API_KEY") {
                    vars.insert("FOREMAN_CODEX_KEY".into(), key);
                }
                for (k, v) in [
                    ("model_provider", json!("foreman")),
                    ("model_providers.foreman.name", json!("foreman")),
                    ("model_providers.foreman.base_url", json!(url)),
                    ("model_providers.foreman.env_key", json!("FOREMAN_CODEX_KEY")),
                    ("model_providers.foreman.wire_api", json!(wire_api)),
                    ("model_providers.foreman.supports_websockets", json!(false)),
                ] {
                    argv.extend(["-c".into(), format!("{k}={v}")]);
                }
            }
            argv.extend(["--sandbox".into(), input.get("sandbox").and_then(Value::as_str).unwrap_or("workspace-write").into()]);
            argv.extend(["-C".into(), ws_seen.join(cwd_rel).display().to_string()]);
            if !trust_repo {
                argv.push("--ignore-rules".into());
            }
            if let Some(m) = input.get("model").and_then(Value::as_str) {
                argv.extend(["-m".into(), m.into()]);
            }
            if let Some(s) = input.get("output_schema") {
                let p = home.join("output-schema.json");
                tokio::fs::write(&p, s.to_string()).await.map_err(|e| StepError::retryable(e.to_string()))?;
                let seen = if in_container { std::path::PathBuf::from("/workspace/.home/output-schema.json") } else { p };
                argv.extend(["--output-schema".into(), seen.display().to_string()]);
            }
            for (name, s) in &servers {
                if let Some(url) = s.get("url").and_then(Value::as_str) {
                    argv.extend(["-c".into(), format!("mcp_servers.{name}.url={}", json!(url))]);
                    if let Some(auth) = s.pointer("/headers/Authorization").and_then(Value::as_str) {
                        let var = format!("FOREMAN_MCP_{}", name.to_uppercase().replace('-', "_"));
                        vars.insert(var.clone(), auth.trim_start_matches("Bearer ").to_owned());
                        argv.extend(["-c".into(), format!("mcp_servers.{name}.bearer_token_env_var={}", json!(var))]);
                    }
                }
            }
            if let Some((id, _, _)) = &resume {
                argv.extend(["resume".into(), id.clone()]);
            }
            argv.push(prompt.clone());
        }
        "generic" => {
            let cmd = input.get("command").and_then(Value::as_array).ok_or_else(|| StepError::fatal("generic driver needs `command`"))?;
            argv = cmd.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect();
            vars.insert("FOREMAN_PROMPT".into(), prompt.clone());
            if let Some((id, _, _)) = &resume {
                vars.insert("FOREMAN_RESUME".into(), id.clone());
            }
        }
        other => return Err(StepError::fatal(format!("unknown agent driver `{other}`"))),
    }
    let argv = if cwd_rel != "." && driver != "codex" {
        // Run from a subdirectory: wrap in `cd`.
        let mut w = vec!["sh".into(), "-c".into(), "cd \"$1\" && shift && exec \"$@\"".into(), "sh".into(), ws_seen.join(cwd_rel).display().to_string()];
        w.extend(argv);
        w
    } else {
        argv
    };
    if let Some((id, own, _)) = &resume {
        ctx.log("system", format!("resuming {driver} session {id} ({})", if *own { "after an interrupted attempt" } else { "from session_key" }));
    }

    let state = Arc::new(Mutex::new(Stream::default()));
    let pending_ids: Arc<Mutex<Vec<String>>> = Arc::default();
    let spec = Spec {
        env_name: &env_name,
        argv,
        vars,
        stdin: (driver == "claude" || driver == "generic").then(|| prompt.clone()),
        log_stdout: driver == "generic",
    };
    let (st2, ids2, ctx2, drv) = (state.clone(), pending_ids.clone(), ctx.clone(), driver.clone());
    let run = sandbox::run(ctx, spec, move |line| {
        let mut st = st2.lock().expect("stream lock");
        let new_id = match drv.as_str() {
            "claude" => claude_event(&ctx2, &mut st, line),
            "codex" => codex_event(&ctx2, &mut st, line),
            _ => None,
        };
        if let Some(id) = new_id {
            ids2.lock().expect("ids lock").push(id);
        }
    });
    // Persist a new session id as soon as it appears, not at the end: a
    // worker that dies mid-run must leave something to --resume.
    let persist = {
        let (ids, ctx, key, driver) = (pending_ids.clone(), ctx.clone(), key.clone(), driver.clone());
        async move {
            loop {
                let next = ids.lock().expect("ids lock").pop();
                if let Some(id) = next {
                    persist_session(&ctx, key.as_deref(), &driver, &id).await;
                }
                tokio::time::sleep(std::time::Duration::from_millis(250)).await;
            }
        }
    };
    let out = tokio::select! {
        r = run => r?,
        () = persist => unreachable!(),
    };
    let leftover: Vec<String> = pending_ids.lock().expect("ids lock").drain(..).collect();
    for id in leftover {
        persist_session(ctx, key.as_deref(), &driver, &id).await;
    }
    let st = std::mem::take(&mut *state.lock().expect("stream lock"));
    if let Some(k) = &key {
        let _ = sqlx::query("UPDATE agent_sessions SET total_cost_usd = total_cost_usd + $2 WHERE key = $1")
            .bind(k)
            .bind(st.cost_usd)
            .execute(ctx.pool())
            .await;
    }
    let text = st.result.clone().or(st.last_text.clone()).unwrap_or_default();
    let structured = st.structured.clone().or_else(|| {
        input.get("output_schema").and(serde_json::from_str::<Value>(text.trim().trim_matches('`').trim_start_matches("json")).ok())
    });
    let output = json!({
        "driver": driver,
        "session_id": st.session_id,
        "result": text,
        "output": structured,
        "cost_usd": st.cost_usd,
        "turns": st.turns,
        "is_error": st.is_error,
        "exit_code": out.code,
    });
    if out.code != 0 || st.is_error {
        // Keep the CLI's own output even when a result event named the error:
        // Claude Code reports a missing --resume session as a bare
        // `error_during_execution` result, with "No conversation found" only
        // on stderr, and resume_not_found() needs that text to fall back.
        let exited = format!("{driver} exited {}: {}", out.code, out.tail(20));
        let why = match st.error.clone() {
            Some(e) if out.code != 0 => format!("{e} ({exited})"),
            Some(e) => e,
            None => exited,
        };
        // The session survives, so a retry resumes it.
        return Err(StepError::retryable(format!("agent failed: {why}")).with_data(output));
    }
    if input.get("output_schema").is_some() && structured.is_none() {
        return Err(StepError::retryable("agent did not return output matching output_schema").with_data(output));
    }
    Ok(output)
}
