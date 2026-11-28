//! Starting runs (with dedup, singleton, concurrency strategies, debounce),
//! cancelling them, and emitting events.

use chrono::Utc;
use foreman_core::expr::{eval_bool, eval_key};
use foreman_core::{ConcurrencyStrategy, SingletonConflict, Workflow};
use serde::Serialize;
use serde_json::{Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::{EngineError, Result, parse_duration};

#[derive(Debug, Clone, Default)]
pub struct TriggerOpts {
    /// Principal: `user:<sub>`, `token:<name>`, `cron:<n>`, `run:<id>`, `cli`.
    pub by: String,
    /// A second trigger with the same key returns the first run.
    pub dedup_key: Option<String>,
    /// Child runs: `(parent run, parent step)`.
    pub parent: Option<(Uuid, String)>,
    /// Webhook triggers pass the request payload so `filter:` can run.
    pub webhook: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "outcome", rename_all = "snake_case")]
pub enum TriggerOutcome {
    Started { run_id: Uuid },
    /// Same dedup key as an earlier run.
    Deduplicated { run_id: Uuid },
    /// Delivered to the live singleton run as a signal.
    Signalled { run_id: Uuid },
    /// Folded into a pending debounced run (input replaced, start pushed back).
    Debounced { run_id: Uuid },
    Skipped { reason: String, run_id: Option<Uuid> },
}

impl TriggerOutcome {
    pub fn run_id(&self) -> Option<Uuid> {
        match self {
            Self::Started { run_id } | Self::Deduplicated { run_id } | Self::Signalled { run_id } | Self::Debounced { run_id } => {
                Some(*run_id)
            }
            Self::Skipped { run_id, .. } => *run_id,
        }
    }
}

const LIVE: &str = "('queued', 'running', 'waiting')";

pub async fn trigger(pool: &PgPool, name: &str, input: Value, opts: TriggerOpts) -> Result<TriggerOutcome> {
    let mut tx = pool.begin().await?;
    let out = trigger_tx(&mut tx, name, input, &opts).await?;
    tx.commit().await?;
    Ok(out)
}

pub(crate) async fn trigger_tx(
    tx: &mut Transaction<'_, Postgres>,
    name: &str,
    input: Value,
    opts: &TriggerOpts,
) -> Result<TriggerOutcome> {
    if !input.is_object() {
        return Err(EngineError::Invalid("run input must be a JSON object".into()));
    }
    // One trigger decision at a time per workflow: singleton, debounce and
    // concurrency checks below are read-then-write.
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended('foreman.trigger:' || $1, 0))")
        .bind(name)
        .execute(&mut **tx)
        .await?;

    let wf_row = foreman_store::latest_workflow(&mut **tx, name)
        .await?
        .ok_or_else(|| EngineError::UnknownWorkflow(name.into()))?;
    let wf: Workflow = serde_json::from_value(wf_row.spec.clone())
        .map_err(|e| EngineError::Invalid(format!("stored spec for {name} does not parse: {e}")))?;
    let ctx = json!({ "input": input, "run": { "workflow": name, "triggered_by": opts.by } });

    if opts.webhook {
        for t in &wf.triggers {
            if let foreman_core::Trigger::Webhook { filter: Some(f), .. } = t
                && !eval_bool(f, &ctx).map_err(|e| EngineError::Invalid(e.to_string()))?
            {
                return Ok(TriggerOutcome::Skipped { reason: "webhook filter did not match".into(), run_id: None });
            }
        }
    }

    if let Some(key) = &opts.dedup_key
        && let Some(id) = sqlx::query_scalar::<_, Uuid>(
            "SELECT r.id FROM runs r JOIN workflows w ON w.id = r.workflow_id WHERE w.name = $1 AND r.dedup_key = $2",
        )
        .bind(name)
        .bind(key)
        .fetch_optional(&mut **tx)
        .await?
    {
        return Ok(TriggerOutcome::Deduplicated { run_id: id });
    }

    let key_of = |expr: &str| eval_key(expr, &ctx).map_err(|e| EngineError::Invalid(e.to_string()));

    let singleton_key = wf.singleton.as_ref().map(|s| key_of(&s.key)).transpose()?;
    if let (Some(s), Some(key)) = (&wf.singleton, &singleton_key) {
        let live: Option<Uuid> = sqlx::query_scalar(sqlx::AssertSqlSafe(format!(
            "SELECT r.id FROM runs r JOIN workflows w ON w.id = r.workflow_id
             WHERE w.name = $1 AND r.singleton_key = $2 AND r.status IN {LIVE} FOR UPDATE OF r"
        )))
        .bind(name)
        .bind(key)
        .fetch_optional(&mut **tx)
        .await?;
        if let Some(live) = live {
            match s.on_conflict {
                SingletonConflict::Skip => {
                    return Ok(TriggerOutcome::Skipped { reason: format!("singleton `{key}` is running"), run_id: Some(live) });
                }
                SingletonConflict::Signal => {
                    sqlx::query(
                        "UPDATE runs SET context = jsonb_set(context, '{signals}', coalesce(context->'signals', '[]') || jsonb_build_array($2::jsonb)), dirty = true WHERE id = $1",
                    )
                    .bind(live)
                    .bind(json!({ "input": input, "by": opts.by, "at": Utc::now() }))
                    .execute(&mut **tx)
                    .await?;
                    return Ok(TriggerOutcome::Signalled { run_id: live });
                }
                SingletonConflict::CancelInProgress => {
                    cancel_run_tx(tx, live, &format!("superseded ({})", opts.by)).await?;
                }
            }
        }
    }

    let concurrency_key = wf.concurrency.as_ref().map(|c| key_of(&c.key)).transpose()?;
    if let (Some(c), Some(key)) = (&wf.concurrency, &concurrency_key) {
        let live: Vec<Uuid> = sqlx::query_scalar(sqlx::AssertSqlSafe(format!(
            "SELECT r.id FROM runs r WHERE r.workflow_id IN (SELECT id FROM workflows WHERE name = $1)
             AND r.concurrency_key = $2 AND r.status IN {LIVE} ORDER BY r.created_at"
        )))
        .bind(name)
        .bind(key)
        .fetch_all(&mut **tx)
        .await?;
        match c.strategy {
            ConcurrencyStrategy::CancelInProgress => {
                for id in live {
                    cancel_run_tx(tx, id, &format!("superseded ({})", opts.by)).await?;
                }
            }
            ConcurrencyStrategy::CancelNewest if live.len() as u32 >= c.max => {
                return Ok(TriggerOutcome::Skipped {
                    reason: format!("concurrency `{key}` is full"),
                    run_id: live.first().copied(),
                });
            }
            // Queue / RoundRobin: the run is created queued and the engine
            // starts it when a slot frees (oldest first, per key).
            _ => {}
        }
    }

    let (debounce_key, start_after) = match &wf.debounce {
        Some(d) => {
            let key = key_of(&d.key)?;
            let window = parse_duration(&d.window)?;
            let start = Utc::now() + chrono::Duration::from_std(window).unwrap_or_default();
            let pending: Option<Uuid> = sqlx::query_scalar(
                "UPDATE runs SET input = $3, start_after = $4, triggered_by = $5
                 WHERE workflow_id IN (SELECT id FROM workflows WHERE name = $1) AND debounce_key = $2 AND status = 'queued'
                 RETURNING id",
            )
            .bind(name)
            .bind(&key)
            .bind(&input)
            .bind(start)
            .bind(&opts.by)
            .fetch_optional(&mut **tx)
            .await?;
            if let Some(id) = pending {
                return Ok(TriggerOutcome::Debounced { run_id: id });
            }
            (Some(key), start)
        }
        None => (None, Utc::now()),
    };

    let run_id: Uuid = sqlx::query_scalar(
        "INSERT INTO runs (workflow_id, input, triggered_by, concurrency_key, singleton_key, dedup_key, parent_run_id,
                           context, debounce_key, start_after)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) RETURNING id",
    )
    .bind(wf_row.id)
    .bind(&input)
    .bind(&opts.by)
    .bind(&concurrency_key)
    .bind(&singleton_key)
    .bind(&opts.dedup_key)
    .bind(opts.parent.as_ref().map(|p| p.0))
    .bind(json!({ "parent_step": opts.parent.as_ref().map(|p| &p.1) }))
    .bind(&debounce_key)
    .bind(start_after)
    .fetch_one(&mut **tx)
    .await?;
    foreman_store::audit(&mut **tx, &opts.by, "run.trigger", Some(&run_id.to_string()), json!({ "workflow": name, "version": wf_row.version }))
        .await?;
    tracing::info!(workflow = name, %run_id, by = %opts.by, "run triggered");
    Ok(TriggerOutcome::Started { run_id })
}

/// Cancel a run: non-terminal steps become cancelled, queued tasks are
/// dropped, leased tasks are asked to stop, open waits are closed.
pub async fn cancel_run(pool: &PgPool, run_id: Uuid, by: &str) -> Result<bool> {
    let mut tx = pool.begin().await?;
    let done = cancel_run_tx(&mut tx, run_id, by).await?;
    tx.commit().await?;
    Ok(done)
}

pub(crate) async fn cancel_run_tx(tx: &mut Transaction<'_, Postgres>, run_id: Uuid, by: &str) -> Result<bool> {
    let n = sqlx::query(sqlx::AssertSqlSafe(format!(
        "UPDATE runs SET status = 'cancelled', finished_at = now(), error = $2, dirty = false
         WHERE id = $1 AND status IN {LIVE}"
    )))
    .bind(run_id)
    .bind(json!({ "message": format!("cancelled by {by}") }))
    .execute(&mut **tx)
    .await?
    .rows_affected();
    if n == 0 {
        return Ok(false);
    }
    stop_steps(tx, run_id, None, "run cancelled").await?;
    foreman_store::audit(&mut **tx, by, "run.cancel", Some(&run_id.to_string()), json!({})).await?;
    // A cancelled child resolves its parent's wait; queued runs behind it on
    // the same concurrency key may start now.
    crate::advance::after_run_finished(tx, run_id).await?;
    Ok(true)
}

/// Stop the non-terminal steps of a run (all, or only `only`): pending and
/// ready steps become cancelled, queued tasks are dropped, leased tasks get
/// cancel_requested, open waitpoints are closed.
pub(crate) async fn stop_steps(
    tx: &mut Transaction<'_, Postgres>,
    run_id: Uuid,
    only: Option<&[String]>,
    reason: &str,
) -> Result<()> {
    let only: Option<Vec<String>> = only.map(<[String]>::to_vec);
    sqlx::query(
        "UPDATE tasks SET status = 'done', applied = true, outcome = $3
         WHERE run_id = $1 AND status = 'queued' AND ($2::text[] IS NULL OR step_id = ANY($2))",
    )
    .bind(run_id)
    .bind(&only)
    .bind(json!({ "ok": false, "error": { "message": reason, "retryable": false } }))
    .execute(&mut **tx)
    .await?;
    sqlx::query(
        "UPDATE tasks SET cancel_requested = true
         WHERE run_id = $1 AND status = 'leased' AND ($2::text[] IS NULL OR step_id = ANY($2))",
    )
    .bind(run_id)
    .bind(&only)
    .execute(&mut **tx)
    .await?;
    sqlx::query(
        "UPDATE waitpoints SET resolved_at = now(), resolution = $3, resolved_by = 'engine'
         WHERE run_id = $1 AND resolved_at IS NULL AND ($2::text[] IS NULL OR step_id = ANY($2))",
    )
    .bind(run_id)
    .bind(&only)
    .bind(json!({ "cancelled": reason }))
    .execute(&mut **tx)
    .await?;
    sqlx::query(
        "UPDATE steps SET status = 'cancelled', finished_at = now(), error = $3
         WHERE run_id = $1 AND status IN ('pending', 'ready', 'running', 'waiting')
           AND ($2::text[] IS NULL OR step_id = ANY($2))",
    )
    .bind(run_id)
    .bind(&only)
    .bind(json!({ "message": reason }))
    .execute(&mut **tx)
    .await?;
    Ok(())
}

/// Store an event and resolve every open `wait.event` it matches.
/// Returns how many waits it resolved.
pub async fn emit_event(pool: &PgPool, key: &str, payload: Value, by: &str) -> Result<usize> {
    let mut tx = pool.begin().await?;
    let n = crate::waits::emit_event_tx(&mut tx, key, payload, by).await?;
    tx.commit().await?;
    Ok(n)
}
