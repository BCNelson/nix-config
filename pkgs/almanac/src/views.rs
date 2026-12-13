//! Saved views (E6) and catalog migrations (E5): both are SDK code run in the
//! sandbox.
//!
//! A **view** is a named function from the catalog (`views` in a catalog
//! file): derived facts that are computed, not stored (a computer's drives
//! and raw storage, maintenance that is due). Views only read.
//!
//! A **migration** reshapes existing data after a catalog change. Each is a
//! TypeScript file in `catalog/migrations/`, run once at startup: its
//! `kb.propose.*` calls become one changeset, applied with the migration's
//! name as the actor and its first comment line as the reason, and recorded
//! in `catalog_migrations` so it never runs twice. A migration that fails is
//! logged and retried at the next start; the server runs regardless.

use anyhow::{Result, anyhow, bail};
use serde_json::{Value, json};
use sqlx::Row;

use crate::app::App;
use crate::changeset::{self, Meta};

/// Bundled migrations, in order. Add new ones at the end; never edit one that
/// has shipped (it has already run on romeo).
const MIGRATIONS: &[(&str, &str)] = &[("0001-computer-cpu-fields", include_str!("../catalog/migrations/0001-computer-cpu-fields.ts"))];

pub fn list(app: &App) -> Vec<Value> {
    app.views.iter().map(|(n, v)| json!({"name": n, "description": v.description, "args": v.args})).collect()
}

/// Run a saved view in a throwaway sandbox session.
pub async fn run(app: &App, name: &str, args: &Value, actor: &str) -> Result<Value> {
    if !app.views.contains_key(name) {
        bail!("no view named `{name}` (have: {})", app.views.keys().cloned().collect::<Vec<_>>().join(", "));
    }
    let session = app.sandbox.session(None).await?;
    let sid = session.lock().await.id.clone();
    let code = format!("return await kb.views[{}]({});", serde_json::to_string(name)?, serde_json::to_string(args)?);
    let out = app.sandbox.run(app, &session, &code, false, actor).await;
    app.sandbox.drop_session(&sid).await;
    let out = out?;
    if !out.ok {
        bail!("view `{name}` failed: {}", out.error.unwrap_or_default());
    }
    Ok(out.value.unwrap_or(Value::Null))
}

/// Apply pending migrations (called once at startup, in the background).
pub async fn migrate(app: App) {
    for (name, code) in MIGRATIONS {
        match run_migration(&app, name, code).await {
            Ok(Some(summary)) => tracing::info!("catalog migration {name}: {summary}"),
            Ok(None) => {}
            Err(e) => tracing::error!("catalog migration {name} failed (will retry at next start): {e:#}"),
        }
    }
}

async fn run_migration(app: &App, name: &str, code: &str) -> Result<Option<String>> {
    if sqlx::query("SELECT 1 FROM catalog_migrations WHERE name = $1").bind(name).fetch_optional(&app.pool).await?.is_some() {
        return Ok(None);
    }
    let reason = code.lines().next().unwrap_or("").trim_start_matches('/').trim().to_owned();
    let actor = format!("migration:{name}");
    let session = app.sandbox.session(None).await?;
    let sid = session.lock().await.id.clone();
    let result = async {
        let out = app.sandbox.run(app, &session, code, false, &actor).await?;
        if !out.ok {
            bail!("{}", out.error.unwrap_or_default());
        }
        let ops = session.lock().await.changeset.clone();
        if ops.is_empty() {
            return Ok((None, "nothing to change".to_owned()));
        }
        let cat = app.catalog().await;
        let o = changeset::apply(&app.pool, &cat, &ops, Meta { actor: &actor, reason: &reason, run_id: None }, false).await?;
        if !o.committed {
            return Err(anyhow!("changeset refused: {}", o.errors.join("; ")));
        }
        Ok((o.changeset_id, format!("{} change(s)", o.changes.iter().filter(|c| !c.starts_with(' ')).count())))
    }
    .await;
    app.sandbox.drop_session(&sid).await;
    let (changeset_id, summary) = result?;
    sqlx::query("INSERT INTO catalog_migrations (name, changeset_id, summary) VALUES ($1, $2, $3)").bind(name).bind(changeset_id).bind(&summary).execute(&app.pool).await?;
    Ok(Some(summary))
}

pub async fn applied(pool: &sqlx::PgPool) -> Result<Vec<Value>> {
    let rows = sqlx::query("SELECT name, applied_at, summary FROM catalog_migrations ORDER BY name").fetch_all(pool).await?;
    Ok(rows
        .iter()
        .map(|r| json!({"name": r.get::<String, _>("name"), "applied_at": r.get::<chrono::DateTime<chrono::Utc>, _>("applied_at"), "summary": r.get::<String, _>("summary")}))
        .collect())
}
