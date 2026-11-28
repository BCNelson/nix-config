//! What a step implementation gets: its task, config, a cancel token, a log
//! sink, checkpoints and the run's workspace directory.

use std::path::PathBuf;
use std::sync::Arc;

use foreman_store::TaskRow;
use serde_json::Value;
use std::sync::Mutex;
use tokio_util::sync::CancellationToken;

use crate::Worker;
use crate::config::Config;

#[derive(Debug)]
pub struct StepError {
    pub message: String,
    pub retryable: bool,
    pub data: Option<Value>,
    /// Not an error: the step suspends (frees its slot) and is re-run from
    /// the top at this time; checkpoints make the re-run cheap.
    pub suspend_until: Option<chrono::DateTime<chrono::Utc>>,
}

impl StepError {
    pub fn fatal(m: impl Into<String>) -> Self {
        Self { message: m.into(), retryable: false, data: None, suspend_until: None }
    }
    pub fn retryable(m: impl Into<String>) -> Self {
        Self { message: m.into(), retryable: true, data: None, suspend_until: None }
    }
    pub fn suspend(until: chrono::DateTime<chrono::Utc>, why: impl Into<String>) -> Self {
        Self { message: why.into(), retryable: true, data: None, suspend_until: Some(until) }
    }
    pub fn with_data(mut self, d: Value) -> Self {
        self.data = Some(d);
        self
    }
}

impl From<sqlx::Error> for StepError {
    fn from(e: sqlx::Error) -> Self {
        Self::retryable(format!("database: {e}"))
    }
}

impl From<foreman_store::StoreError> for StepError {
    fn from(e: foreman_store::StoreError) -> Self {
        Self::retryable(format!("database: {e}"))
    }
}

pub type StepResult = Result<Value, StepError>;

#[derive(Clone)]
pub struct StepCtx {
    pub worker: Worker,
    pub task: TaskRow,
    pub cancel: CancellationToken,
    logs: Arc<Mutex<Vec<(String, String)>>>,
    /// Per-execution counters for auto-numbered checkpoint names.
    seq: Arc<Mutex<std::collections::HashMap<String, i32>>>,
}

impl StepCtx {
    pub(crate) fn new(worker: Worker, task: TaskRow, cancel: CancellationToken) -> Self {
        let ctx = Self { worker, task, cancel, logs: Arc::default(), seq: Arc::default() };
        // Flush buffered log lines every 500ms so the UI tails them live.
        let flusher = ctx.clone();
        tokio::spawn(async move {
            let mut every = tokio::time::interval(std::time::Duration::from_millis(500));
            loop {
                tokio::select! {
                    _ = every.tick() => flusher.flush_logs().await,
                    () = flusher.cancel.cancelled() => break,
                }
            }
        });
        ctx
    }

    pub fn config(&self) -> &Config {
        &self.worker.config
    }

    pub fn pool(&self) -> &sqlx::PgPool {
        &self.worker.pool
    }

    /// The run's workspace: shared by every step of a run on this worker.
    pub async fn workspace(&self) -> Result<PathBuf, StepError> {
        let dir = self.config().worker.workspaces_dir.join(self.task.run_id.to_string());
        tokio::fs::create_dir_all(&dir).await.map_err(|e| StepError::retryable(format!("creating workspace: {e}")))?;
        Ok(dir)
    }

    pub fn log(&self, stream: &str, line: impl Into<String>) {
        let mut line: String = line.into();
        if line.len() > 16_384 {
            let mut cut = 16_384;
            while !line.is_char_boundary(cut) {
                cut -= 1;
            }
            line.truncate(cut);
            line.push_str(" …[truncated]");
        }
        self.logs.lock().expect("log lock").push((stream.to_owned(), line));
    }

    pub async fn flush_logs(&self) {
        let batch: Vec<(String, String)> = std::mem::take(&mut *self.logs.lock().expect("log lock"));
        if batch.is_empty() {
            return;
        }
        // Group consecutive lines by stream to keep it to a few inserts.
        let mut i = 0;
        while i < batch.len() {
            let stream = batch[i].0.clone();
            let mut lines = Vec::new();
            while i < batch.len() && batch[i].0 == stream {
                lines.push(batch[i].1.clone());
                i += 1;
            }
            if let Err(e) = foreman_store::append_log(self.pool(), self.task.run_id, Some(&self.task.step_id), &stream, &lines).await {
                tracing::warn!(error = %e, "writing run log failed");
            }
        }
    }

    pub async fn checkpoint_get(&self, name: &str) -> Result<Option<Value>, StepError> {
        Ok(foreman_store::checkpoint_get(self.pool(), self.task.run_id, &self.task.step_id, name, 0).await?)
    }

    pub async fn checkpoint_put(&self, name: &str, value: &Value) -> Result<(), StepError> {
        Ok(foreman_store::checkpoint_put(self.pool(), self.task.run_id, &self.task.step_id, name, 0, value).await?)
    }

    /// Resolve a connection: by explicit name in `input[field]`, else the
    /// first connection of `kind`.
    pub fn connection(&self, input: &Value, field: &str, kind: &str) -> Result<(String, crate::config::Connection), StepError> {
        let cfg = self.config();
        if let Some(name) = input.get(field).and_then(Value::as_str) {
            return cfg.connection(name).map(|c| (name.to_owned(), c.clone())).map_err(StepError::fatal);
        }
        cfg.connection_of_kind(kind)
            .map(|(n, c)| (n.to_owned(), c.clone()))
            .ok_or_else(|| StepError::fatal(format!("no `{field}` given and no connection of kind `{kind}` configured")))
    }
}

impl StepCtx {
    /// A short-lived JWT for a forge Authorized Integration, carrying claims
    /// Forgejo's claim rules can match on (`workflow`, `repository`, …).
    pub async fn forge_jwt(&self, audience: &str, input: &Value) -> Result<String, StepError> {
        let issuer = self.worker.issuer().map_err(StepError::retryable)?;
        let (workflow, triggered_by): (String, String) = sqlx::query_as(
            "SELECT w.name, r.triggered_by FROM runs r JOIN workflows w ON w.id = r.workflow_id WHERE r.id = $1",
        )
        .bind(self.task.run_id)
        .fetch_one(self.pool())
        .await?;
        let mut claims = serde_json::Map::new();
        claims.insert("workflow".into(), Value::String(workflow.clone()));
        claims.insert("run_id".into(), Value::String(self.task.run_id.to_string()));
        claims.insert("step_id".into(), Value::String(self.task.step_id.clone()));
        claims.insert("attempt".into(), Value::from(self.task.attempt));
        claims.insert("triggered_by".into(), Value::String(triggered_by));
        if let Some(repo) = input.get("repo").and_then(Value::as_str) {
            claims.insert("repository".into(), Value::String(repo.to_owned()));
        }
        issuer.mint(audience, &format!("foreman:{workflow}:{}", self.task.run_id), claims).map_err(StepError::fatal)
    }

    fn next_seq(&self, name: &str) -> i32 {
        let mut m = self.seq.lock().expect("seq lock");
        let n = m.entry(name.to_owned()).or_insert(0);
        let cur = *n;
        *n += 1;
        cur
    }

    /// Durable memoization (Absurd-style): the first execution runs `f` and
    /// stores its JSON result; any re-execution of this step (retry after a
    /// crash, resume after a suspend) gets the stored value back. Repeated
    /// names in a loop are numbered automatically (`name`, `name#2`, …).
    pub async fn checkpoint<T, F, Fut>(&self, name: &str, f: F) -> Result<T, StepError>
    where
        T: serde::Serialize + serde::de::DeserializeOwned,
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Result<T, StepError>>,
    {
        let seq = self.next_seq(name);
        if let Some(v) = foreman_store::checkpoint_get(self.pool(), self.task.run_id, &self.task.step_id, name, seq).await? {
            return serde_json::from_value(v).map_err(|e| StepError::fatal(format!("checkpoint `{name}` no longer matches its type: {e}")));
        }
        let out = f().await?;
        let v = serde_json::to_value(&out).map_err(|e| StepError::fatal(e.to_string()))?;
        foreman_store::checkpoint_put(self.pool(), self.task.run_id, &self.task.step_id, name, seq, &v).await?;
        Ok(out)
    }

    /// Durable sleep: frees the worker slot and resumes the step afterwards.
    pub async fn sleep(&self, d: std::time::Duration) -> Result<(), StepError> {
        let wake: chrono::DateTime<chrono::Utc> = self
            .checkpoint("sleep", || async { Ok(chrono::Utc::now() + chrono::Duration::from_std(d).unwrap_or_default()) })
            .await?;
        if chrono::Utc::now() >= wake {
            return Ok(());
        }
        Err(StepError::suspend(wake, format!("sleeping until {wake}")))
    }

    /// Durable wait for an event emitted after this wait first started.
    /// Polls (suspending between polls, so no slot is held).
    pub async fn wait_for_event(&self, key: &str, filter: Option<&str>, timeout: std::time::Duration) -> Result<Value, StepError> {
        let started: chrono::DateTime<chrono::Utc> = self.checkpoint("wait_for_event", || async { Ok(chrono::Utc::now()) }).await?;
        let events: Vec<Value> = sqlx::query_scalar("SELECT payload FROM events WHERE key = $1 AND created_at >= $2 ORDER BY id")
            .bind(key)
            .bind(started)
            .fetch_all(self.pool())
            .await?;
        for e in events {
            let ok = match filter {
                None => true,
                Some(f) => foreman_core::expr::eval_bool(f, &serde_json::json!({ "event": e })).unwrap_or(false),
            };
            if ok {
                return Ok(e);
            }
        }
        if chrono::Utc::now() - started > chrono::Duration::from_std(timeout).unwrap_or_default() {
            return Err(StepError::fatal(format!("timed out waiting for event `{key}`")));
        }
        Err(StepError::suspend(chrono::Utc::now() + chrono::Duration::seconds(2), format!("waiting for event `{key}`")))
    }

    /// Start a child run (once, memoized) and return its id.
    pub async fn spawn(&self, workflow: &str, input: Value) -> Result<uuid::Uuid, StepError> {
        let parent = (self.task.run_id, self.task.step_id.clone());
        self.checkpoint(&format!("spawn:{workflow}"), || async {
            let opts = foreman_engine::TriggerOpts {
                by: format!("run:{}", parent.0),
                dedup_key: Some(format!("sdk-spawn:{}:{}:{workflow}:{}", parent.0, parent.1, uuid::Uuid::new_v4())),
                parent: Some(parent.clone()),
                webhook: false,
            };
            let out = foreman_engine::trigger(self.pool(), workflow, input, opts).await.map_err(|e| StepError::fatal(e.to_string()))?;
            out.run_id().ok_or_else(|| StepError::fatal(format!("child not started: {out:?}")))
        })
        .await
    }

    /// Wait (durably) for a run to finish; returns `{status, steps}`.
    pub async fn wait_run(&self, run: uuid::Uuid) -> Result<Value, StepError> {
        let status: String = sqlx::query_scalar("SELECT status::text FROM runs WHERE id = $1").bind(run).fetch_one(self.pool()).await?;
        if !matches!(status.as_str(), "succeeded" | "failed" | "cancelled") {
            return Err(StepError::suspend(chrono::Utc::now() + chrono::Duration::seconds(1), format!("waiting for run {run}")));
        }
        let steps: Vec<(String, Option<Value>)> =
            sqlx::query_as("SELECT step_id, output FROM steps WHERE run_id = $1 AND status = 'completed'").bind(run).fetch_all(self.pool()).await?;
        let steps: serde_json::Map<String, Value> = steps.into_iter().map(|(k, v)| (k, v.unwrap_or(Value::Null))).collect();
        Ok(serde_json::json!({ "run_id": run, "status": status, "steps": steps }))
    }
}

pub fn str_field<'a>(input: &'a Value, name: &str) -> Result<&'a str, StepError> {
    input.get(name).and_then(Value::as_str).ok_or_else(|| StepError::fatal(format!("missing string field `{name}`")))
}
