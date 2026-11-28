//! Running commands for steps: on the worker host (`local`) or in a rootless
//! Podman container (`podman`). Either way the run's workspace is the
//! working directory (`/workspace` in containers), stdout/stderr stream into
//! the run log line by line, and cancellation kills the process.

use std::collections::{BTreeMap, VecDeque};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;

use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio_util::sync::CancellationToken;

use crate::config::{Backend, Config, Environment};
use crate::ctx::{StepCtx, StepError};

const TAIL_LINES: usize = 2000;

#[derive(Debug, Default)]
pub struct Output {
    pub code: i32,
    pub stdout: VecDeque<String>,
    pub stderr: VecDeque<String>,
    /// stdout and stderr interleaved, in arrival order.
    pub combined: VecDeque<String>,
}

impl Output {
    pub fn tail(&self, n: usize) -> String {
        let skip = self.combined.len().saturating_sub(n);
        self.combined.iter().skip(skip).cloned().collect::<Vec<_>>().join("\n")
    }
    pub fn stdout_text(&self) -> String {
        self.stdout.iter().cloned().collect::<Vec<_>>().join("\n")
    }
}

pub struct Spec<'a> {
    pub env_name: &'a str,
    pub argv: Vec<String>,
    pub vars: BTreeMap<String, String>,
    pub stdin: Option<String>,
    /// Log stdout lines under this stream name (`stdout`, or `agent` when a
    /// driver parses them itself and logs a summary instead).
    pub log_stdout: bool,
}

fn push_tail(q: &mut VecDeque<String>, line: String) {
    if q.len() == TAIL_LINES {
        q.pop_front();
    }
    q.push_back(line);
}

/// Run a command for a step. `on_stdout` sees every stdout line (agent
/// drivers parse their JSON event streams there).
pub async fn run(ctx: &StepCtx, spec: Spec<'_>, mut on_stdout: impl FnMut(&str) + Send) -> Result<Output, StepError> {
    let env = ctx.config().environment(spec.env_name).map_err(StepError::fatal)?;
    let ws = ctx.workspace().await?;
    let home = ws.join(".home");
    tokio::fs::create_dir_all(&home).await.map_err(|e| StepError::retryable(e.to_string()))?;

    if env.backend == Backend::Podman {
        ensure_image(ctx.config(), spec.env_name, &env).await.map_err(StepError::retryable)?;
    }
    let container = format!("foreman-{}-{}", ctx.task.id, ctx.task.attempt);
    let mut cmd = match env.backend {
        Backend::Local => local_command(&env, &ws, &home, &spec),
        Backend::Podman => podman_command(ctx.config(), &env, &ws, &container, &spec)?,
    };
    cmd.stdin(if spec.stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = cmd.spawn().map_err(|e| StepError::fatal(format!("starting {:?}: {e}", spec.argv.first())))?;
    if let Some(input) = spec.stdin {
        let mut stdin = child.stdin.take().expect("piped stdin");
        tokio::spawn(async move {
            let _ = stdin.write_all(input.as_bytes()).await;
        });
    }
    let mut out_lines = BufReader::new(child.stdout.take().expect("piped stdout")).lines();
    let mut err_lines = BufReader::new(child.stderr.take().expect("piped stderr")).lines();
    let mut out = Output::default();
    let (mut out_done, mut err_done) = (false, false);
    let cancel: CancellationToken = ctx.cancel.clone();
    while !(out_done && err_done) {
        tokio::select! {
            l = out_lines.next_line(), if !out_done => match l {
                Ok(Some(l)) => {
                    on_stdout(&l);
                    if spec.log_stdout { ctx.log("stdout", l.clone()); }
                    push_tail(&mut out.combined, l.clone());
                    push_tail(&mut out.stdout, l);
                }
                _ => out_done = true,
            },
            l = err_lines.next_line(), if !err_done => match l {
                Ok(Some(l)) => {
                    ctx.log("stderr", l.clone());
                    push_tail(&mut out.combined, l.clone());
                    push_tail(&mut out.stderr, l);
                }
                _ => err_done = true,
            },
            () = cancel.cancelled() => {
                terminate(ctx.config(), &env, &container, &mut child).await;
                return Err(StepError::fatal("cancelled"));
            }
        }
    }
    let status = tokio::select! {
        s = child.wait() => s.map_err(|e| StepError::retryable(e.to_string()))?,
        () = cancel.cancelled() => {
            terminate(ctx.config(), &env, &container, &mut child).await;
            return Err(StepError::fatal("cancelled"));
        }
    };
    out.code = status.code().unwrap_or(-1);
    Ok(out)
}

async fn terminate(cfg: &Config, env: &Environment, container: &str, child: &mut tokio::process::Child) {
    // SIGINT first: agent CLIs record the interrupted turn on SIGINT.
    if let Some(pid) = child.id() {
        let _ = Command::new("kill").args(["-INT", &pid.to_string()]).status().await;
        if tokio::time::timeout(std::time::Duration::from_secs(10), child.wait()).await.is_ok() {
            return;
        }
    }
    if env.backend == Backend::Podman {
        let _ = Command::new(&cfg.worker.podman).args(["kill", container]).status().await;
    }
    let _ = child.kill().await;
}

fn local_command(env: &Environment, ws: &Path, home: &Path, spec: &Spec<'_>) -> Command {
    let mut cmd = Command::new(&spec.argv[0]);
    cmd.args(&spec.argv[1..]).current_dir(ws).env_clear();
    let mut path: Vec<String> = env.path.iter().map(|p| p.display().to_string()).collect();
    if let Ok(p) = std::env::var("PATH") {
        path.push(p);
    }
    cmd.env("PATH", path.join(":"))
        .env("HOME", home)
        .env("WORKSPACE", ws)
        .env("LANG", "C.UTF-8")
        .env("TERM", "dumb");
    for passthrough in ["SSL_CERT_FILE", "NIX_SSL_CERT_FILE", "TZDIR", "NIX_REMOTE", "NIX_PATH"] {
        if let Ok(v) = std::env::var(passthrough) {
            cmd.env(passthrough, v);
        }
    }
    for (k, v) in env.env.iter().chain(spec.vars.iter()) {
        cmd.env(k, v);
    }
    cmd
}

fn podman_command(cfg: &Config, env: &Environment, ws: &Path, container: &str, spec: &Spec<'_>) -> Result<Command, StepError> {
    let image = env.image.as_deref().ok_or_else(|| StepError::fatal("podman environment has no image"))?;
    let mut cmd = Command::new(&cfg.worker.podman);
    cmd.args(["run", "--rm", "--name", container, "--userns=keep-id", "--pull=never"]);
    cmd.arg("-v").arg(format!("{}:/workspace:rw", ws.display()));
    cmd.args(["-w", "/workspace", "-e", "HOME=/workspace/.home", "-e", "WORKSPACE=/workspace"]);
    if spec.stdin.is_some() {
        cmd.arg("-i");
    }
    if let Some(n) = &env.network {
        cmd.arg(format!("--network={n}"));
    }
    if let Some(m) = &env.memory {
        cmd.arg(format!("--memory={m}"));
    }
    if let Some(c) = &env.cpus {
        cmd.arg(format!("--cpus={c}"));
    }
    for (k, v) in env.env.iter().chain(spec.vars.iter()) {
        cmd.arg("-e").arg(format!("{k}={v}"));
    }
    cmd.arg(image).args(&spec.argv);
    // podman itself needs a normal environment (XDG_RUNTIME_DIR etc.).
    Ok(cmd)
}

/// One load at a time: concurrent `podman load`s of the same archive just
/// duplicate work.
static IMAGE_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// Make sure a podman environment's image is in local storage, loading the
/// Nix-built archive if needed.
pub async fn ensure_image(cfg: &Config, name: &str, env: &Environment) -> Result<(), String> {
    let (Some(image), Some(archive)) = (&env.image, &env.image_archive) else { return Ok(()) };
    let _guard = IMAGE_LOCK.lock().await;
    let exists = Command::new(&cfg.worker.podman).args(["image", "exists", image]).status().await;
    if matches!(exists, Ok(s) if s.success()) {
        return Ok(());
    }
    tracing::info!(environment = %name, %image, archive = %archive.display(), "loading image");
    match Command::new(&cfg.worker.podman).arg("load").arg("-i").arg(archive).output().await {
        Ok(o) if o.status.success() => Ok(()),
        Ok(o) => Err(format!("podman load failed: {}", String::from_utf8_lossy(&o.stderr).trim())),
        Err(e) => Err(format!("podman load failed: {e}")),
    }
}

/// Warm up every podman environment's image at worker start.
pub async fn prepare_images(cfg: Arc<Config>) {
    for (name, env) in &cfg.environments {
        if env.backend == Backend::Podman
            && let Err(e) = ensure_image(&cfg, name, env).await
        {
            tracing::error!(environment = %name, error = %e, "preparing image failed");
        }
    }
}

/// Remove workspaces of runs that finished more than `keep_workspaces` ago.
pub async fn workspace_janitor(pool: sqlx::PgPool, cfg: Arc<Config>, shutdown: CancellationToken) {
    let keep = humantime::parse_duration(&cfg.worker.keep_workspaces).unwrap_or(std::time::Duration::from_secs(86400));
    loop {
        if let Ok(mut dir) = tokio::fs::read_dir(&cfg.worker.workspaces_dir).await {
            while let Ok(Some(e)) = dir.next_entry().await {
                let Some(id) = e.file_name().to_str().and_then(|s| s.parse::<uuid::Uuid>().ok()) else { continue };
                let done: Option<bool> = sqlx::query_scalar(
                    "SELECT finished_at < now() - $2 * interval '1 second' FROM runs WHERE id = $1",
                )
                .bind(id)
                .bind(keep.as_secs_f64())
                .fetch_optional(&pool)
                .await
                .ok()
                .flatten()
                .flatten();
                // Unknown run (deleted) or finished long enough ago.
                if done.unwrap_or(true) {
                    let path: PathBuf = e.path();
                    tracing::info!(workspace = %path.display(), "removing old workspace");
                    let _ = make_writable_and_remove(&path).await;
                }
            }
        }
        tokio::select! {
            () = shutdown.cancelled() => return,
            () = tokio::time::sleep(std::time::Duration::from_secs(3600)) => {}
        }
    }
}

/// Nix store copies and git objects are read-only; chmod before removing.
async fn make_writable_and_remove(path: &Path) -> std::io::Result<()> {
    let _ = Command::new("chmod").arg("-R").arg("u+w").arg(path).status().await;
    tokio::fs::remove_dir_all(path).await
}
