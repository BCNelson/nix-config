//! The code sandbox: a Deno process per session that runs TypeScript against
//! the SDK, with every SDK call answered here over stdio.
//!
//! Isolation comes from Deno's permission model (no --allow-* except reading
//! the session directory, which holds only generated files) on top of the
//! service's systemd hardening. The sandbox never touches the database: reads
//! go through crate::graph with row limits, and writes only queue operations
//! on the session's changeset, which a separate commit applies.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::Mutex;
use uuid::Uuid;

use crate::app::App;
use crate::changeset::{self, Meta, Op};
use crate::graph;
use crate::search;

const MAX_OUTPUT: usize = 64 * 1024;
const HEADER_LINES: usize = 2;

#[derive(Clone)]
pub struct SandboxConfig {
    pub deno: PathBuf,
    pub state_dir: PathBuf,
    pub timeout: Duration,
    pub memory_mb: u32,
    pub idle: Duration,
}

struct Proc {
    child: Child,
    stdin: ChildStdin,
    stdout: Lines<BufReader<ChildStdout>>,
}

pub struct Session {
    pub id: String,
    dir: PathBuf,
    proc: Option<Proc>,
    pub changeset: Vec<Op>,
    runs: u32,
    last_used: Instant,
    /// Ids of records the code has read, for citations.
    pub consulted: Vec<String>,
    /// Catalog version the d.ts in `dir` was written for.
    dts_version: u64,
}

#[derive(Debug, Serialize, Default)]
pub struct RunOutput {
    pub session: String,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<Value>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub logs: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Type errors from `deno check`; the code was not run.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub type_errors: Option<String>,
    /// Operations waiting in this session's changeset.
    pub pending_changes: usize,
}

#[derive(Clone)]
pub struct Sandbox {
    pub cfg: SandboxConfig,
    sessions: Arc<Mutex<HashMap<String, Arc<Mutex<Session>>>>>,
}

impl Sandbox {
    pub fn new(cfg: SandboxConfig) -> Result<Self> {
        let sessions_dir = cfg.state_dir.join("sessions");
        // Sessions do not survive a restart (their Deno processes are gone).
        let _ = std::fs::remove_dir_all(&sessions_dir);
        std::fs::create_dir_all(&sessions_dir).with_context(|| format!("creating {}", sessions_dir.display()))?;
        std::fs::create_dir_all(cfg.state_dir.join("deno"))?;
        std::fs::write(cfg.state_dir.join("runtime.ts"), include_str!("../sdk/runtime.ts"))?;
        Ok(Self { cfg, sessions: Arc::new(Mutex::new(HashMap::new())) })
    }

    pub async fn session(&self, id: Option<&str>) -> Result<Arc<Mutex<Session>>> {
        let mut map = self.sessions.lock().await;
        if let Some(id) = id {
            return map.get(id).cloned().ok_or_else(|| anyhow!("no sandbox session `{id}` (sessions expire after {} idle minutes)", self.cfg.idle.as_secs() / 60));
        }
        let id = Uuid::new_v4().simple().to_string()[..12].to_owned();
        let dir = self.cfg.state_dir.join("sessions").join(&id);
        std::fs::create_dir_all(&dir)?;
        let s = Arc::new(Mutex::new(Session { id: id.clone(), dir, proc: None, changeset: Vec::new(), runs: 0, last_used: Instant::now(), consulted: Vec::new(), dts_version: 0 }));
        map.insert(id, s.clone());
        Ok(s)
    }

    pub async fn drop_session(&self, id: &str) {
        if let Some(s) = self.sessions.lock().await.remove(id) {
            let mut s = s.lock().await;
            if let Some(mut p) = s.proc.take() {
                let _ = p.child.kill().await;
            }
            let _ = std::fs::remove_dir_all(&s.dir);
        }
    }

    /// Kill sessions idle for longer than the configured time.
    pub async fn reaper(self) {
        loop {
            tokio::time::sleep(Duration::from_secs(60)).await;
            let ids: Vec<String> = {
                let map = self.sessions.lock().await;
                let mut out = Vec::new();
                for (id, s) in map.iter() {
                    if let Ok(s) = s.try_lock()
                        && s.last_used.elapsed() > self.cfg.idle
                    {
                        out.push(id.clone());
                    }
                }
                out
            };
            for id in ids {
                tracing::debug!("reaping idle sandbox session {id}");
                self.drop_session(&id).await;
            }
        }
    }

    fn deno_env(&self, cmd: &mut Command) {
        cmd.env_clear()
            .env("DENO_DIR", self.cfg.state_dir.join("deno"))
            .env("NO_COLOR", "1")
            .env("DENO_NO_UPDATE_CHECK", "1")
            .env("HOME", &self.cfg.state_dir);
    }

    async fn start(&self, dir: &Path) -> Result<Proc> {
        let mut cmd = Command::new(&self.cfg.deno);
        self.deno_env(&mut cmd);
        cmd.arg("run")
            .args(["--quiet", "--no-prompt", "--no-config", "--no-lock", "--no-remote", "--no-npm", "--cached-only"])
            .arg(format!("--allow-read={}", dir.display()))
            .arg(format!("--v8-flags=--max-old-space-size={}", self.cfg.memory_mb))
            .arg(self.cfg.state_dir.join("runtime.ts"))
            .current_dir(dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        let mut child = cmd.spawn().with_context(|| format!("starting {}", self.cfg.deno.display()))?;
        let stdin = child.stdin.take().expect("piped");
        let stdout = BufReader::new(child.stdout.take().expect("piped")).lines();
        Ok(Proc { child, stdin, stdout })
    }

    async fn check(&self, dir: &Path, file: &Path) -> Result<Option<String>> {
        let mut cmd = Command::new(&self.cfg.deno);
        self.deno_env(&mut cmd);
        cmd.arg("check")
            .args(["--quiet", "--no-config", "--no-lock", "--no-remote", "--no-npm"])
            .arg(file)
            .current_dir(dir)
            .stdin(Stdio::null())
            .kill_on_drop(true);
        let out = tokio::time::timeout(Duration::from_secs(60), cmd.output()).await.map_err(|_| anyhow!("deno check timed out"))??;
        if out.status.success() {
            return Ok(None);
        }
        let mut msg = String::from_utf8_lossy(&out.stderr).into_owned();
        msg.push_str(&String::from_utf8_lossy(&out.stdout));
        if msg.trim().is_empty() {
            // Killed without a word: a signal (seccomp, OOM) or a startup failure.
            bail!("deno check failed without output ({})", out.status);
        }
        // Point at the caller's code, not the generated wrapper.
        let fname = file.file_name().and_then(|f| f.to_str()).unwrap_or_default().to_owned();
        let msg = rewrite_positions(&msg, &fname).replace(&format!("file://{}/", dir.display()), "");
        Ok(Some(truncate(&msg, 8000)))
    }

    /// Run code in a session. `check` type-checks first and returns type
    /// errors instead of running.
    pub async fn run(&self, app: &App, session: &Arc<Mutex<Session>>, code: &str, check: bool, actor: &str) -> Result<RunOutput> {
        let mut s = session.lock().await;
        s.last_used = Instant::now();
        s.runs += 1;
        let n = s.runs;
        let (cat_version, dts) = app.dts().await;
        if s.dts_version != cat_version {
            std::fs::write(s.dir.join("kb.d.ts"), dts.as_bytes())?;
            std::fs::write(s.dir.join("views.ts"), views_module(&app.views))?;
            s.dts_version = cat_version;
        }
        let file = s.dir.join(format!("run_{n}.ts"));
        let src = format!(
            "import type {{ Kb, Session }} from \"./kb.d.ts\"; import {{ makeViews }} from \"./views.ts\";\nexport default async function main(kb: Kb, session: Session): Promise<unknown> {{ kb.views = makeViews(kb);\n{code}\n}}\n"
        );
        std::fs::write(&file, src)?;
        let mut out = RunOutput { session: s.id.clone(), ..Default::default() };
        if check && let Some(errs) = self.check(&s.dir, &file).await? {
            out.type_errors = Some(errs);
            out.pending_changes = s.changeset.len();
            return Ok(out);
        }
        if s.proc.is_none() {
            let dir = s.dir.clone();
            s.proc = Some(self.start(&dir).await?);
        }
        let deadline = Instant::now() + self.cfg.timeout;
        let result = self.drive(app, &mut s, n, &file, deadline, actor).await;
        match result {
            Ok(done) => {
                out.ok = done.get("ok").and_then(Value::as_bool).unwrap_or(false);
                out.logs = done.get("logs").and_then(|l| serde_json::from_value(l.clone()).ok()).unwrap_or_default();
                if out.ok {
                    let v = done.get("value").cloned().unwrap_or(Value::Null);
                    let text = v.to_string();
                    if text.len() > MAX_OUTPUT {
                        out.value = Some(json!({"truncated": true, "bytes": text.len(), "preview": truncate(&text, MAX_OUTPUT)}));
                        out.logs.push(format!("(result was {} bytes; return less, e.g. select fields or aggregate)", text.len()));
                    } else {
                        out.value = Some(v);
                    }
                } else {
                    let e = done.get("error").and_then(Value::as_str).unwrap_or("unknown error");
                    out.error = Some(truncate(&rewrite_positions(e, file.file_name().and_then(|f| f.to_str()).unwrap_or_default()), 4000));
                }
            }
            Err(e) => {
                // The process may be wedged (infinite loop, OOM): start over.
                if let Some(mut p) = s.proc.take() {
                    let _ = p.child.kill().await;
                }
                out.error = Some(format!("{e:#} (the session's Deno process was restarted; `session` variables are lost, the pending changeset is kept)"));
            }
        }
        out.pending_changes = s.changeset.len();
        let _ = std::fs::remove_file(&file);
        Ok(out)
    }

    async fn drive(&self, app: &App, s: &mut Session, n: u32, file: &Path, deadline: Instant, actor: &str) -> Result<Value> {
        {
            let p = s.proc.as_mut().expect("started");
            let line = json!({"t": "run", "id": n, "file": file}).to_string() + "\n";
            p.stdin.write_all(line.as_bytes()).await.context("sandbox process died")?;
        }
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                bail!("timed out after {}s", self.cfg.timeout.as_secs());
            }
            let line = {
                let p = s.proc.as_mut().expect("started");
                match tokio::time::timeout(remaining, p.stdout.next_line()).await {
                    Err(_) => bail!("timed out after {}s", self.cfg.timeout.as_secs()),
                    Ok(Ok(Some(l))) => l,
                    Ok(Ok(None)) => bail!("the sandbox process exited (out of memory?)"),
                    Ok(Err(e)) => return Err(e.into()),
                }
            };
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                continue; // stray output from user code writing to stdout directly
            };
            match msg.get("t").and_then(Value::as_str) {
                Some("done") if msg.get("id").and_then(Value::as_u64) == Some(n as u64) => return Ok(msg),
                Some("call") => {
                    let id = msg.get("id").cloned().unwrap_or(Value::Null);
                    let method = msg.get("method").and_then(Value::as_str).unwrap_or_default().to_owned();
                    let params = msg.get("params").cloned().unwrap_or(json!({}));
                    let reply = match dispatch(app, s, &method, params, actor).await {
                        Ok(result) => {
                            graph::collect_ids(&result, &mut s.consulted);
                            json!({"t": "reply", "id": id, "ok": true, "result": result})
                        }
                        Err(e) => json!({"t": "reply", "id": id, "ok": false, "error": format!("{e:#}")}),
                    };
                    let p = s.proc.as_mut().expect("started");
                    p.stdin.write_all((reply.to_string() + "\n").as_bytes()).await.context("sandbox process died")?;
                }
                _ => {}
            }
        }
    }
}

/// The saved views as a module the run files import. Not type-checked (a
/// broken view must not fail every run's check); each view is a function body
/// with `kb` and `args` in scope.
fn views_module(views: &std::collections::BTreeMap<String, crate::catalog::ViewSpec>) -> String {
    let mut out = String::from("// @ts-nocheck\n// Generated from the catalog's views.\nexport function makeViews(kb: any): any {\n  const views: any = {};\n");
    for (name, v) in views {
        out.push_str(&format!("  views[{name:?}] = async (args = {{}}) => {{\n{}\n  }};\n", v.code));
    }
    out.push_str("  return views;\n}\n");
    out
}

fn truncate(s: &str, max: usize) -> String {
    if s.len() <= max { s.to_owned() } else { format!("{}… ({} more bytes)", &s[..s.floor_char_boundary(max)], s.len() - max) }
}

/// "run_3.ts:5:10" -> "line 3:10" of the caller's code.
fn rewrite_positions(msg: &str, fname: &str) -> String {
    let mut out = String::with_capacity(msg.len());
    let mut rest = msg;
    while let Some(pos) = rest.find(fname) {
        // Drop the path prefix before the file name (file:///var/lib/... ).
        let before = &rest[..pos];
        let cut = before.rfind(|c: char| c.is_whitespace() || c == '(' ).map(|i| i + 1).unwrap_or(0);
        out.push_str(&before[..cut]);
        let after = &rest[pos + fname.len()..];
        if let Some(stripped) = after.strip_prefix(':') {
            let digits: String = stripped.chars().take_while(char::is_ascii_digit).collect();
            if let Ok(line) = digits.parse::<usize>() {
                out.push_str(&format!("code line {}", line.saturating_sub(HEADER_LINES)));
                rest = &stripped[digits.len()..];
                continue;
            }
        }
        out.push_str("code");
        rest = after;
    }
    out.push_str(rest);
    out
}

fn str_param<'a>(p: &'a Value, k: &str) -> Result<&'a str> {
    p.get(k).and_then(Value::as_str).ok_or_else(|| anyhow!("`{k}` is required"))
}

async fn dispatch(app: &App, s: &mut Session, method: &str, p: Value, actor: &str) -> Result<Value> {
    let pool = &app.pool;
    match method {
        "get" => {
            let id = graph::node_id(pool, str_param(&p, "id")?).await?;
            graph::get(pool, id).await
        }
        "find" => Ok(Value::Array(graph::find(pool, &serde_json::from_value(p)?).await?)),
        "resolve" => Ok(Value::Array(search::resolve(pool, &app.embedder, &serde_json::from_value(p)?, &app.catalog().await.unique_fields()).await?)),
        "neighbors" => graph::neighbors(pool, &serde_json::from_value(p)?).await,
        "path" => graph::path(pool, str_param(&p, "from")?, str_param(&p, "to")?, p.get("max_depth").and_then(Value::as_u64).map(|d| d as u32)).await,
        "events" => Ok(Value::Array(graph::events(pool, &serde_json::from_value(p)?).await?)),
        "search" => {
            let (hits, degraded) = search::search(pool, &app.embedder, &serde_json::from_value(p)?).await?;
            if let Some(d) = degraded {
                tracing::warn!("{d}");
            }
            Ok(Value::Array(hits))
        }
        "history" => Ok(Value::Array(graph::history(pool, str_param(&p, "id")?, p.get("limit").and_then(Value::as_i64)).await?)),
        "catalog" => Ok(app.catalog().await.to_json()),
        "documents.search" => crate::documents::search(app, str_param(&p, "query")?, p.get("store").and_then(Value::as_str), p.get("limit").and_then(Value::as_u64).unwrap_or(10).clamp(1, 30) as usize).await,
        "documents.read" => {
            let id: Uuid = str_param(&p, "id")?.parse().map_err(|_| anyhow!("id is not a UUID"))?;
            crate::documents::read(&app.pool, id, p.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize, p.get("length").and_then(Value::as_u64).unwrap_or(6000) as usize).await
        }
        "documents.stores" => Ok(Value::Array(app.stores.describe())),
        "changeset" => Ok(serde_json::to_value(&s.changeset)?),
        "preview" => {
            let cat = app.catalog().await;
            let o = changeset::apply(pool, &cat, &s.changeset, Meta { actor, reason: "preview", run_id: None }, true).await?;
            Ok(json!({"ok": o.ok, "changes": o.changes, "errors": o.errors, "warnings": o.warnings}))
        }
        "propose" => {
            let op: Op = serde_json::from_value(p).map_err(|e| anyhow!("bad proposal: {e}"))?;
            let r = match &op {
                Op::UpsertNode { id: None, tmp, .. } => {
                    let label = tmp.clone().unwrap_or_else(|| format!("n{}", s.changeset.len()));
                    let op = match op {
                        Op::UpsertNode { id, type_, name, aliases, props, traits, as_of, .. } => Op::UpsertNode { id, tmp: Some(label.clone()), type_, name, aliases, props, traits, as_of },
                        o => o,
                    };
                    s.changeset.push(op);
                    json!({"index": s.changeset.len() - 1, "ref": format!("tmp:{label}")})
                }
                _ => {
                    s.changeset.push(op);
                    json!({"index": s.changeset.len() - 1})
                }
            };
            Ok(r)
        }
        other => bail!("unknown SDK method `{other}`"),
    }
}

impl Session {
    pub fn take_changeset(&mut self) -> Vec<Op> {
        std::mem::take(&mut self.changeset)
    }
}
