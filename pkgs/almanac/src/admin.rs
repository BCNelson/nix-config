//! Librarian runs and catalog proposals: shared by the MCP tools and the web API.

use anyhow::{Result, bail};
use serde_json::{Value, json};
use sqlx::{PgPool, Row};
use uuid::Uuid;

pub async fn list_runs(pool: &PgPool, limit: i64, kind: Option<&str>) -> Result<Vec<Value>> {
    let rows = sqlx::query(
        "SELECT id, kind, input, output, status, actor, rating, feedback, started_at, finished_at, model
           FROM runs WHERE ($2::text IS NULL OR kind = $2) ORDER BY started_at DESC LIMIT $1",
    )
    .bind(limit.clamp(1, 200))
    .bind(kind)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .iter()
        .map(|r| {
            json!({
                "id": r.get::<Uuid, _>("id"), "kind": r.get::<String, _>("kind"), "input": r.get::<String, _>("input"),
                "output": r.get::<Option<Value>, _>("output"), "status": r.get::<String, _>("status"), "actor": r.get::<String, _>("actor"),
                "model": r.get::<Option<String>, _>("model"), "rating": r.get::<Option<i32>, _>("rating"), "feedback": r.get::<Option<String>, _>("feedback"),
                "started_at": r.get::<chrono::DateTime<chrono::Utc>, _>("started_at"),
                "finished_at": r.get::<Option<chrono::DateTime<chrono::Utc>>, _>("finished_at"),
            })
        })
        .collect())
}

pub async fn rate_run(pool: &PgPool, id: Uuid, rating: i32, feedback: Option<&str>) -> Result<bool> {
    if !(1..=5).contains(&rating) {
        bail!("rating is 1-5");
    }
    let n = sqlx::query("UPDATE runs SET rating = $2, feedback = $3 WHERE id = $1").bind(id).bind(rating).bind(feedback).execute(pool).await?.rows_affected();
    Ok(n == 1)
}

pub async fn list_proposals(pool: &PgPool, status: &str) -> Result<Vec<Value>> {
    let rows = sqlx::query(
        "SELECT id, kind, name, definition, rationale, proposed_by, status, created_at
           FROM proposals WHERE $1 = 'all' OR status = $1 ORDER BY created_at DESC LIMIT 100",
    )
    .bind(status)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .iter()
        .map(|r| {
            json!({
                "id": r.get::<Uuid, _>("id"), "kind": r.get::<String, _>("kind"), "name": r.get::<String, _>("name"),
                "definition": r.get::<Value, _>("definition"), "rationale": r.get::<String, _>("rationale"),
                "proposed_by": r.get::<String, _>("proposed_by"), "status": r.get::<String, _>("status"),
                "created_at": r.get::<chrono::DateTime<chrono::Utc>, _>("created_at"),
            })
        })
        .collect())
}
