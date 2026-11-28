//! Row types and the small queries shared by the engine, workers and API.

use chrono::{DateTime, Utc};
use serde::Serialize;
use serde_json::Value;
use sqlx::{FromRow, PgExecutor, PgPool};
use uuid::Uuid;

use crate::StoreError;

#[derive(Debug, Clone, FromRow, Serialize)]
pub struct RunRow {
    pub id: Uuid,
    pub workflow_id: i64,
    pub workflow: String,
    pub version: i32,
    pub status: String,
    pub input: Value,
    pub context: Value,
    pub triggered_by: String,
    pub concurrency_key: Option<String>,
    pub singleton_key: Option<String>,
    pub parent_run_id: Option<Uuid>,
    pub error: Option<Value>,
    pub created_at: DateTime<Utc>,
    pub started_at: Option<DateTime<Utc>>,
    pub finished_at: Option<DateTime<Utc>>,
    pub start_after: DateTime<Utc>,
}

pub const RUN_COLUMNS: &str = "r.id, r.workflow_id, w.name AS workflow, w.version, r.status::text AS status, r.input, r.context, \
     r.triggered_by, r.concurrency_key, r.singleton_key, r.parent_run_id, r.error, r.created_at, r.started_at, r.finished_at, r.start_after";

#[derive(Debug, Clone, FromRow, Serialize)]
pub struct StepRow {
    pub step_id: String,
    pub section: String,
    pub status: String,
    pub attempt: i32,
    pub iteration: i32,
    pub output: Option<Value>,
    pub error: Option<Value>,
    pub loop_checked: bool,
    pub started_at: Option<DateTime<Utc>>,
    pub finished_at: Option<DateTime<Utc>>,
}

pub const STEP_COLUMNS: &str =
    "step_id, section, status::text AS status, attempt, iteration, output, error, loop_checked, started_at, finished_at";

#[derive(Debug, Clone, FromRow, Serialize)]
pub struct TaskRow {
    pub id: i64,
    pub run_id: Uuid,
    pub step_id: String,
    pub attempt: i32,
    pub tag: String,
    pub kind: String,
    pub input: Value,
    pub timeout_ms: Option<i64>,
}

pub const TASK_COLUMNS: &str = "id, run_id, step_id, attempt, tag, kind, input, timeout_ms";

pub async fn get_run(pool: &PgPool, id: Uuid) -> Result<Option<RunRow>, StoreError> {
    Ok(sqlx::query_as::<_, RunRow>(sqlx::AssertSqlSafe(format!(
        "SELECT {RUN_COLUMNS} FROM runs r JOIN workflows w ON w.id = r.workflow_id WHERE r.id = $1"
    )))
    .bind(id)
    .fetch_optional(pool)
    .await?)
}

pub async fn list_runs(
    pool: &PgPool,
    workflow: Option<&str>,
    status: Option<&str>,
    limit: i64,
) -> Result<Vec<RunRow>, StoreError> {
    Ok(sqlx::query_as::<_, RunRow>(sqlx::AssertSqlSafe(format!(
        "SELECT {RUN_COLUMNS} FROM runs r JOIN workflows w ON w.id = r.workflow_id
         WHERE ($1::text IS NULL OR w.name = $1) AND ($2::text IS NULL OR r.status::text = $2)
         ORDER BY r.created_at DESC LIMIT $3"
    )))
    .bind(workflow)
    .bind(status)
    .bind(limit)
    .fetch_all(pool)
    .await?)
}

pub async fn steps<'e>(exec: impl PgExecutor<'e>, run_id: Uuid) -> Result<Vec<StepRow>, StoreError> {
    Ok(sqlx::query_as::<_, StepRow>(sqlx::AssertSqlSafe(format!(
        "SELECT {STEP_COLUMNS} FROM steps WHERE run_id = $1 ORDER BY started_at NULLS LAST, step_id"
    )))
    .bind(run_id)
    .fetch_all(exec)
    .await?)
}

#[derive(Debug, Clone, FromRow, Serialize)]
pub struct WorkflowRow {
    pub id: i64,
    pub name: String,
    pub version: i32,
    pub spec: Value,
    pub source: String,
    pub created_at: DateTime<Utc>,
}

/// The newest version of every workflow.
pub async fn latest_workflows(pool: &PgPool) -> Result<Vec<WorkflowRow>, StoreError> {
    Ok(sqlx::query_as::<_, WorkflowRow>(
        "SELECT DISTINCT ON (name) id, name, version, spec, source, created_at FROM workflows ORDER BY name, version DESC",
    )
    .fetch_all(pool)
    .await?)
}

pub async fn latest_workflow<'e>(exec: impl PgExecutor<'e>, name: &str) -> Result<Option<WorkflowRow>, StoreError> {
    Ok(sqlx::query_as::<_, WorkflowRow>(
        "SELECT id, name, version, spec, source, created_at FROM workflows WHERE name = $1 ORDER BY version DESC LIMIT 1",
    )
    .bind(name)
    .fetch_optional(exec)
    .await?)
}

pub async fn mark_dirty<'e>(exec: impl PgExecutor<'e>, run_id: Uuid) -> Result<(), StoreError> {
    sqlx::query("UPDATE runs SET dirty = true WHERE id = $1").bind(run_id).execute(exec).await?;
    Ok(())
}

/// Append log lines for a step (stdout/stderr/agent events/system notes).
pub async fn append_log<'e>(
    exec: impl PgExecutor<'e>,
    run_id: Uuid,
    step_id: Option<&str>,
    stream: &str,
    lines: &[String],
) -> Result<(), StoreError> {
    if lines.is_empty() {
        return Ok(());
    }
    sqlx::query(
        "INSERT INTO run_log (run_id, step_id, stream, line) SELECT $1, $2, $3, unnest($4::text[])",
    )
    .bind(run_id)
    .bind(step_id)
    .bind(stream)
    .bind(lines)
    .execute(exec)
    .await?;
    Ok(())
}

#[derive(Debug, Clone, FromRow, Serialize)]
pub struct LogRow {
    pub id: i64,
    pub step_id: Option<String>,
    pub ts: DateTime<Utc>,
    pub stream: String,
    pub line: String,
}

pub async fn read_log(pool: &PgPool, run_id: Uuid, after_id: i64, limit: i64) -> Result<Vec<LogRow>, StoreError> {
    Ok(sqlx::query_as::<_, LogRow>(
        "SELECT id, step_id, ts, stream, line FROM run_log WHERE run_id = $1 AND id > $2 ORDER BY id LIMIT $3",
    )
    .bind(run_id)
    .bind(after_id)
    .bind(limit)
    .fetch_all(pool)
    .await?)
}

pub async fn audit<'e>(
    exec: impl PgExecutor<'e>,
    principal: &str,
    action: &str,
    target: Option<&str>,
    detail: Value,
) -> Result<(), StoreError> {
    sqlx::query("INSERT INTO audit_log (principal, action, target, detail) VALUES ($1, $2, $3, $4)")
        .bind(principal)
        .bind(action)
        .bind(target)
        .bind(detail)
        .execute(exec)
        .await?;
    Ok(())
}

/// Memoized sub-result inside a step. Returns the stored value if one exists.
pub async fn checkpoint_get<'e>(
    exec: impl PgExecutor<'e>,
    run_id: Uuid,
    step_id: &str,
    name: &str,
    seq: i32,
) -> Result<Option<Value>, StoreError> {
    Ok(sqlx::query_scalar("SELECT value FROM checkpoints WHERE run_id = $1 AND step_id = $2 AND name = $3 AND seq = $4")
        .bind(run_id)
        .bind(step_id)
        .bind(name)
        .bind(seq)
        .fetch_optional(exec)
        .await?)
}

pub async fn checkpoint_put<'e>(
    exec: impl PgExecutor<'e>,
    run_id: Uuid,
    step_id: &str,
    name: &str,
    seq: i32,
    value: &Value,
) -> Result<(), StoreError> {
    sqlx::query(
        "INSERT INTO checkpoints (run_id, step_id, name, seq, value) VALUES ($1, $2, $3, $4, $5)
         ON CONFLICT (run_id, step_id, name, seq) DO UPDATE SET value = EXCLUDED.value",
    )
    .bind(run_id)
    .bind(step_id)
    .bind(name)
    .bind(seq)
    .bind(value)
    .execute(exec)
    .await?;
    Ok(())
}
