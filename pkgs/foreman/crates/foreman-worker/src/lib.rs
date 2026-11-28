//! The foreman worker: claims tasks with `FOR UPDATE SKIP LOCKED`, runs them
//! (each in its own tokio task, up to `slots` at once), heartbeats the lease,
//! honours cancellation, and writes the outcome back onto the task row. It
//! never touches steps or runs beyond marking the run dirty: the engine
//! applies outcomes.

pub mod config;
mod ctx;
pub mod issuer;
mod sandbox;
mod steps;

use std::sync::Arc;
use std::time::Duration;

use foreman_store::TaskRow;
use serde_json::{Value, json};
use sqlx::PgPool;
use sqlx::postgres::PgListener;
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;

pub use config::Config;
pub use ctx::{StepCtx, StepError};
pub use steps::WORKER_KINDS;

/// A custom (SDK) step implementation.
pub type Handler = Arc<dyn Fn(StepCtx, Value) -> futures::future::BoxFuture<'static, Result<Value, StepError>> + Send + Sync>;

#[derive(Clone)]
pub struct Worker {
    pub pool: PgPool,
    pub config: Arc<Config>,
    pub name: String,
    pub lease: Duration,
    pub custom: Arc<std::collections::HashMap<String, Handler>>,
    issuer: Arc<std::sync::Mutex<Option<Arc<issuer::Issuer>>>>,
}

impl Worker {
    pub fn new(pool: PgPool, config: Config, name: String) -> Self {
        Self { pool, config: Arc::new(config), name, lease: Duration::from_secs(30), custom: Arc::default(), issuer: Arc::default() }
    }

    /// The JWT issuer. Workers only read the key the server created (and
    /// retry later if it isn't there yet); it is cached once loaded.
    pub fn issuer(&self) -> Result<Arc<issuer::Issuer>, String> {
        let mut slot = self.issuer.lock().expect("issuer lock");
        if let Some(i) = &*slot {
            return Ok(i.clone());
        }
        let cfg = self.config.issuer.as_ref().ok_or("no `issuer` configured (needed for audience-based connections)")?;
        let base = self.config.base_url.as_deref().ok_or("no `base_url` configured (it is the JWT issuer)")?;
        let i = Arc::new(issuer::Issuer::load_existing(cfg, base)?);
        *slot = Some(i.clone());
        Ok(i)
    }

    /// Add custom step kinds (`sdk:<worker>/<fn>` → handler).
    pub fn with_custom(mut self, custom: std::collections::HashMap<String, Handler>) -> Self {
        self.custom = Arc::new(custom);
        self
    }

    /// Claim up to `n` tasks for our tags.
    async fn claim(&self, n: i64) -> Result<Vec<TaskRow>, sqlx::Error> {
        let tags = &self.config.worker.tags;
        let tasks: Vec<TaskRow> = sqlx::query_as(sqlx::AssertSqlSafe(format!(
            "WITH c AS (
                 SELECT id FROM tasks WHERE status = 'queued' AND tag = ANY($1) AND available_at <= now()
                 ORDER BY priority DESC, available_at LIMIT $2 FOR UPDATE SKIP LOCKED)
             UPDATE tasks t SET status = 'leased', lease_owner = $3, lease_expires_at = now() + $4 * interval '1 second'
             FROM c WHERE t.id = c.id RETURNING {}",
            foreman_store::TASK_COLUMNS.split(", ").map(|c| format!("t.{c}")).collect::<Vec<_>>().join(", ")
        )))
        .bind(tags)
        .bind(n)
        .bind(&self.name)
        .bind(self.lease.as_secs_f64())
        .fetch_all(&self.pool)
        .await?;
        for t in &tasks {
            sqlx::query("UPDATE steps SET status = 'running' WHERE run_id = $1 AND step_id = $2 AND status IN ('ready', 'waiting') AND attempt = $3")
                .bind(t.run_id)
                .bind(&t.step_id)
                .bind(t.attempt)
                .execute(&self.pool)
                .await?;
        }
        Ok(tasks)
    }

    /// Extend the lease; returns Some(cancel_requested) or None if the lease
    /// was lost (expired and reaped).
    async fn heartbeat(&self, task_id: i64) -> Result<Option<bool>, sqlx::Error> {
        sqlx::query_scalar(
            "UPDATE tasks SET lease_expires_at = now() + $3 * interval '1 second'
             WHERE id = $1 AND lease_owner = $2 AND status = 'leased' RETURNING cancel_requested",
        )
        .bind(task_id)
        .bind(&self.name)
        .bind(self.lease.as_secs_f64())
        .fetch_optional(&self.pool)
        .await
    }

    async fn finish(&self, task: &TaskRow, outcome: Value) -> Result<(), sqlx::Error> {
        let n = sqlx::query(
            "UPDATE tasks SET status = 'done', outcome = $3 WHERE id = $1 AND lease_owner = $2 AND status = 'leased'",
        )
        .bind(task.id)
        .bind(&self.name)
        .bind(&outcome)
        .execute(&self.pool)
        .await?
        .rows_affected();
        if n == 0 {
            tracing::warn!(task = task.id, "lease lost before finishing; outcome dropped");
        }
        sqlx::query("UPDATE runs SET dirty = true WHERE id = $1").bind(task.run_id).execute(&self.pool).await?;
        Ok(())
    }

    /// Put the task back in the queue for `until`, freeing this slot. The
    /// step shows as waiting meanwhile.
    async fn suspend(&self, task: &TaskRow, until: chrono::DateTime<chrono::Utc>) -> Result<(), sqlx::Error> {
        sqlx::query(
            "UPDATE tasks SET status = 'queued', lease_owner = NULL, lease_expires_at = NULL, available_at = $3
             WHERE id = $1 AND lease_owner = $2 AND status = 'leased'",
        )
        .bind(task.id)
        .bind(&self.name)
        .bind(until)
        .execute(&self.pool)
        .await?;
        sqlx::query("UPDATE steps SET status = 'waiting' WHERE run_id = $1 AND step_id = $2 AND status = 'running' AND attempt = $3")
            .bind(task.run_id)
            .bind(&task.step_id)
            .bind(task.attempt)
            .execute(&self.pool)
            .await?;
        Ok(())
    }

    /// Execute one task to completion, with heartbeats, timeout and cancel.
    pub async fn execute(&self, task: TaskRow) {
        let cancel = CancellationToken::new();
        let ctx = StepCtx::new(self.clone(), task.clone(), cancel.clone());
        let hb = {
            let me = self.clone();
            let cancel = cancel.clone();
            let id = task.id;
            tokio::spawn(async move {
                let mut every = tokio::time::interval(me.lease / 3);
                every.tick().await;
                loop {
                    every.tick().await;
                    match me.heartbeat(id).await {
                        Ok(Some(false)) => {}
                        Ok(Some(true)) => {
                            tracing::info!(task = id, "cancel requested");
                            cancel.cancel();
                        }
                        Ok(None) => {
                            tracing::warn!(task = id, "lease lost");
                            cancel.cancel();
                            break;
                        }
                        Err(e) => tracing::warn!(task = id, error = %e, "heartbeat failed"),
                    }
                }
            })
        };
        tracing::info!(task = task.id, run_id = %task.run_id, step = %task.step_id, kind = %task.kind, attempt = task.attempt, "running task");
        let timeout = task.timeout_ms.map(|ms| Duration::from_millis(ms as u64));
        let fut = async {
            match self.custom.get(&task.kind) {
                Some(h) => h(ctx.clone(), task.input.clone()).await,
                None => steps::run(&ctx, &task.kind, task.input.clone()).await,
            }
        };
        let result = tokio::select! {
            r = async {
                match timeout {
                    Some(t) => tokio::time::timeout(t, fut).await.unwrap_or_else(|_| Err(StepError::retryable(format!("timed out after {}", humantime::format_duration(t))))),
                    None => fut.await,
                }
            } => r,
            () = cancel.cancelled() => Err(StepError::fatal("cancelled")),
        };
        // Let a cancelled child process finish dying, then flush logs.
        cancel.cancel();
        ctx.flush_logs().await;
        hb.abort();
        if let Err(StepError { suspend_until: Some(until), message, .. }) = &result {
            ctx.log("system", format!("suspended: {message}"));
            ctx.flush_logs().await;
            if let Err(e) = self.suspend(&task, *until).await {
                tracing::error!(task = task.id, error = %e, "suspending task failed");
            }
            return;
        }
        let outcome = match result {
            Ok(output) => json!({ "ok": true, "output": output }),
            Err(e) => {
                ctx.log("system", format!("error: {}", e.message));
                ctx.flush_logs().await;
                json!({ "ok": false, "error": { "message": e.message, "retryable": e.retryable, "data": e.data } })
            }
        };
        if let Err(e) = self.finish(&task, outcome).await {
            tracing::error!(task = task.id, error = %e, "recording outcome failed");
        }
    }

    /// Claim and run tasks until `shutdown` fires.
    pub async fn run(self, shutdown: CancellationToken) -> Result<(), sqlx::Error> {
        let slots = Arc::new(Semaphore::new(self.config.worker.slots.max(1)));
        let mut listener = PgListener::connect_with(&self.pool).await?;
        listener.listen("foreman_tasks").await?;
        tracing::info!(name = %self.name, tags = ?self.config.worker.tags, slots = self.config.worker.slots, "worker running");
        // Image loading can take a while (and must not hold up host steps):
        // warm up in the background; podman steps also load on demand.
        tokio::spawn(sandbox::prepare_images(self.config.clone()));
        let janitor = tokio::spawn(sandbox::workspace_janitor(self.pool.clone(), self.config.clone(), shutdown.clone()));
        loop {
            let free = slots.available_permits();
            if free > 0 {
                match self.claim(free as i64).await {
                    Ok(tasks) => {
                        for t in tasks {
                            let permit = slots.clone().acquire_owned().await.expect("semaphore open");
                            let me = self.clone();
                            tokio::spawn(async move {
                                me.execute(t).await;
                                drop(permit);
                            });
                        }
                    }
                    Err(e) => tracing::warn!(error = %e, "claim failed"),
                }
            }
            tokio::select! {
                () = shutdown.cancelled() => break,
                _ = tokio::time::timeout(Duration::from_secs(2), listener.recv()) => {}
            }
        }
        janitor.abort();
        // Give running tasks a moment; their leases expire and they retry
        // elsewhere if we die mid-way.
        let _ = tokio::time::timeout(Duration::from_secs(20), slots.acquire_many(self.config.worker.slots.max(1) as u32)).await;
        tracing::info!("worker stopped");
        Ok(())
    }
}
