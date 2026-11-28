//! Waitpoints: a step that waits (approval, event, sleep, child run) holds no
//! worker slot; it sits in `waiting` until its waitpoint resolves or times out.

use std::time::Duration;

use chrono::{DateTime, Utc};
use foreman_core::expr::eval_bool;
use serde::Serialize;
use serde_json::{Value, json};
use sqlx::{FromRow, PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::Result;
use crate::advance::set_step;

pub(crate) async fn open_waitpoint(
    tx: &mut Transaction<'_, Postgres>,
    run_id: Uuid,
    step_id: &str,
    kind: &str,
    spec: Value,
    timeout: Option<Duration>,
) -> Result<Uuid> {
    let timeout_at = timeout.map(|d| Utc::now() + chrono::Duration::from_std(d).unwrap_or_default());
    Ok(sqlx::query_scalar(
        "INSERT INTO waitpoints (run_id, step_id, iteration, kind, spec, timeout_at)
         VALUES ($1, $2, 0, $3::waitpoint_kind, $4, $5) RETURNING id",
    )
    .bind(run_id)
    .bind(step_id)
    .bind(kind)
    .bind(spec)
    .bind(timeout_at)
    .fetch_one(&mut **tx)
    .await?)
}

/// Close a waitpoint and complete (or fail) its step. No-op if it was
/// already resolved or its step is no longer waiting.
pub(crate) async fn resolve_waitpoint(
    tx: &mut Transaction<'_, Postgres>,
    wp: Uuid,
    run_id: Uuid,
    step_id: &str,
    resolution: &Value,
    by: &str,
    success: bool,
) -> Result<bool> {
    let n = sqlx::query(
        "UPDATE waitpoints SET resolved_at = now(), resolution = $2, resolved_by = $3 WHERE id = $1 AND resolved_at IS NULL",
    )
    .bind(wp)
    .bind(resolution)
    .bind(by)
    .execute(&mut **tx)
    .await?
    .rows_affected();
    if n == 0 {
        return Ok(false);
    }
    let waiting: Option<String> =
        sqlx::query_scalar("SELECT status::text FROM steps WHERE run_id = $1 AND step_id = $2 FOR UPDATE")
            .bind(run_id)
            .bind(step_id)
            .fetch_optional(&mut **tx)
            .await?;
    if waiting.as_deref() != Some("waiting") {
        return Ok(false);
    }
    if success {
        set_step(tx, run_id, step_id, "completed", Some(resolution.clone()), None).await?;
    } else {
        set_step(tx, run_id, step_id, "failed", None, Some(resolution.clone())).await?;
    }
    foreman_store::mark_dirty(&mut **tx, run_id).await?;
    Ok(true)
}

fn event_matches(spec: &Value, payload: &Value) -> bool {
    match spec.get("filter").and_then(Value::as_str) {
        None => true,
        Some(f) => eval_bool(f, &json!({ "event": payload })).unwrap_or(false),
    }
}

/// Emits and wait-openings for one key are serialized (until commit), so an
/// event can't slip between "wait checks the cache" and "emit checks open
/// waits" in two concurrent transactions.
pub(crate) async fn lock_event_key(tx: &mut Transaction<'_, Postgres>, key: &str) -> Result<()> {
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended('foreman.event:' || $1, 0))")
        .bind(key)
        .execute(&mut **tx)
        .await?;
    Ok(())
}

pub(crate) async fn emit_event_tx(tx: &mut Transaction<'_, Postgres>, key: &str, payload: Value, by: &str) -> Result<usize> {
    lock_event_key(tx, key).await?;
    sqlx::query("INSERT INTO events (key, payload, emitted_by) VALUES ($1, $2, $3)")
        .bind(key)
        .bind(&payload)
        .bind(by)
        .execute(&mut **tx)
        .await?;
    let open: Vec<(Uuid, Uuid, String, Value)> = sqlx::query_as(
        "SELECT id, run_id, step_id, spec FROM waitpoints WHERE kind = 'event' AND resolved_at IS NULL AND spec->>'key' = $1 FOR UPDATE",
    )
    .bind(key)
    .fetch_all(&mut **tx)
    .await?;
    let mut n = 0;
    for (wp, run, step, spec) in open {
        if event_matches(&spec, &payload) && resolve_waitpoint(tx, wp, run, &step, &json!({ "event": payload, "key": key }), by, true).await? {
            n += 1;
        }
    }
    Ok(n)
}

pub(crate) async fn match_cached_events(
    tx: &mut Transaction<'_, Postgres>,
    wp: Uuid,
    since: DateTime<Utc>,
    spec: &Value,
) -> Result<()> {
    let key = spec.get("key").and_then(Value::as_str).unwrap_or_default();
    let events: Vec<(Value, String)> =
        sqlx::query_as("SELECT payload, emitted_by FROM events WHERE key = $1 AND created_at >= $2 ORDER BY id")
            .bind(key)
            .bind(since)
            .fetch_all(&mut **tx)
            .await?;
    let (run_id, step_id): (Uuid, String) = sqlx::query_as("SELECT run_id, step_id FROM waitpoints WHERE id = $1")
        .bind(wp)
        .fetch_one(&mut **tx)
        .await?;
    if let Some((payload, by)) = events.into_iter().find(|(p, _)| event_matches(spec, p)) {
        resolve_waitpoint(tx, wp, run_id, &step_id, &json!({ "event": payload, "key": key }), &by, true).await?;
    }
    Ok(())
}

/// Resolve waits whose deadline passed: sleeps complete, everything else
/// fails with "timed out".
pub(crate) async fn expire_waits(pool: &PgPool) -> Result<usize> {
    let mut tx = pool.begin().await?;
    let due: Vec<(Uuid, Uuid, String, String)> = sqlx::query_as(
        "SELECT id, run_id, step_id, kind::text FROM waitpoints
         WHERE resolved_at IS NULL AND timeout_at <= now() ORDER BY timeout_at LIMIT 200 FOR UPDATE SKIP LOCKED",
    )
    .fetch_all(&mut *tx)
    .await?;
    let n = due.len();
    for (wp, run, step, kind) in due {
        if kind == "sleep" {
            resolve_waitpoint(&mut tx, wp, run, &step, &json!({ "slept": true }), "engine", true).await?;
        } else {
            resolve_waitpoint(&mut tx, wp, run, &step, &json!({ "message": format!("{kind} wait timed out"), "timed_out": true }), "engine", false)
                .await?;
        }
    }
    tx.commit().await?;
    Ok(n)
}

#[derive(Debug, Clone, FromRow, Serialize)]
pub struct ApprovalRow {
    pub id: Uuid,
    pub run_id: Uuid,
    pub step_id: String,
    pub workflow: String,
    pub spec: Value,
    pub created_at: DateTime<Utc>,
    pub timeout_at: Option<DateTime<Utc>>,
    pub resolved_at: Option<DateTime<Utc>>,
    pub resolution: Option<Value>,
    pub resolved_by: Option<String>,
}

const APPROVAL_COLUMNS: &str = "wp.id, wp.run_id, wp.step_id, w.name AS workflow, wp.spec, wp.created_at, wp.timeout_at, wp.resolved_at, wp.resolution, wp.resolved_by";

/// Open approvals (or one by id, open or not).
pub async fn open_approvals(pool: &PgPool, id: Option<Uuid>) -> Result<Vec<ApprovalRow>> {
    Ok(sqlx::query_as::<_, ApprovalRow>(sqlx::AssertSqlSafe(format!(
        "SELECT {APPROVAL_COLUMNS} FROM waitpoints wp JOIN runs r ON r.id = wp.run_id JOIN workflows w ON w.id = r.workflow_id
         WHERE wp.kind = 'approval' AND (($1::uuid IS NULL AND wp.resolved_at IS NULL) OR wp.id = $1)
         ORDER BY wp.created_at"
    )))
    .bind(id)
    .fetch_all(pool)
    .await?)
}

#[derive(Debug, thiserror::Error)]
pub enum ResolveError {
    #[error("no such approval")]
    NotFound,
    #[error("already resolved")]
    AlreadyResolved,
    #[error("`{0}` is not one of the allowed actions")]
    BadAction(String),
    #[error(transparent)]
    Engine(#[from] crate::EngineError),
}

/// Resolve an approval with form data `{action, note, ...}`. The step's
/// output is the form data plus `by`.
pub async fn resolve_approval(pool: &PgPool, id: Uuid, form: Value, by: &str) -> std::result::Result<Value, ResolveError> {
    let mut tx = pool.begin().await.map_err(crate::EngineError::from)?;
    let row: Option<(Uuid, String, Value, Option<DateTime<Utc>>)> =
        sqlx::query_as("SELECT run_id, step_id, spec, resolved_at FROM waitpoints WHERE id = $1 AND kind = 'approval' FOR UPDATE")
            .bind(id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(crate::EngineError::from)?;
    let Some((run_id, step_id, spec, resolved)) = row else { return Err(ResolveError::NotFound) };
    if resolved.is_some() {
        return Err(ResolveError::AlreadyResolved);
    }
    let action = form.get("action").and_then(Value::as_str).unwrap_or("approve").to_owned();
    let allowed: Vec<String> = spec
        .pointer("/form/action")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
        .unwrap_or_else(|| vec!["approve".into(), "reject".into()]);
    if !allowed.contains(&action) {
        return Err(ResolveError::BadAction(action));
    }
    let mut out = form.as_object().cloned().unwrap_or_default();
    out.insert("action".into(), json!(action));
    out.insert("by".into(), json!(by));
    let out = Value::Object(out);
    // "reject" fails the step unless the workflow lists actions explicitly
    // (then every listed action completes it and `if:` decides what follows).
    let success = spec.pointer("/form/action").is_some() || action != "reject";
    resolve_waitpoint(&mut tx, id, run_id, &step_id, &out, by, success).await?;
    foreman_store::audit(&mut *tx, by, "approval.resolve", Some(&id.to_string()), out.clone()).await.map_err(crate::EngineError::from)?;
    tx.commit().await.map_err(crate::EngineError::from)?;
    Ok(out)
}
