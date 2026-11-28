//! Postgres access for foreman. Queries are runtime-checked (`sqlx::query`)
//! rather than `query!` macros so building needs no live database or
//! offline `.sqlx` cache; the VM test exercises them against a real server.

use foreman_core::Workflow;
use sha2::{Digest, Sha256};
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
use sqlx::{PgPool, Row};
use std::str::FromStr;

pub mod models;
pub mod tokens;

pub use models::*;
pub use sqlx;
pub use tokens::*;

static MIGRATOR: sqlx::migrate::Migrator = sqlx::migrate!("./migrations");

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error(transparent)]
    Db(#[from] sqlx::Error),
    #[error(transparent)]
    Migrate(#[from] sqlx::migrate::MigrateError),
}

/// Connect with a URL such as `postgres:///foreman?host=/run/postgresql`
/// (peer auth over the unix socket, as every service on romeo does).
pub async fn connect(url: &str, max_connections: u32) -> Result<PgPool, StoreError> {
    let opts = PgConnectOptions::from_str(url)?.application_name("foreman");
    Ok(PgPoolOptions::new().max_connections(max_connections).connect_with(opts).await?)
}

pub async fn migrate(pool: &PgPool) -> Result<(), StoreError> {
    MIGRATOR.run(pool).await?;
    Ok(())
}

/// Readiness: the database answers and every migration this binary knows
/// about has been applied.
pub async fn ready(pool: &PgPool) -> Result<bool, StoreError> {
    let applied: i64 = sqlx::query_scalar("SELECT count(*) FROM _sqlx_migrations WHERE success")
        .fetch_one(pool)
        .await?;
    Ok(applied as usize >= MIGRATOR.iter().count())
}

/// The stable hash a spec is deduplicated on. `Workflow` serializes
/// deterministically (struct field order, `BTreeMap` for `with`).
pub fn spec_hash(wf: &Workflow) -> String {
    let json = serde_json::to_vec(wf).expect("workflow serializes");
    hex::encode(Sha256::digest(json))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Registered {
    pub id: i64,
    pub version: i32,
    /// False when an identical spec was already registered.
    pub created: bool,
}

/// Store a workflow definition. An unchanged spec returns the existing
/// version; a changed one becomes `max(version) + 1`. Runs pin the version
/// they started with, so in-flight runs are unaffected by edits.
pub async fn register_workflow(pool: &PgPool, wf: &Workflow, source: &str) -> Result<Registered, StoreError> {
    let hash = spec_hash(wf);
    let spec = serde_json::to_value(wf).expect("workflow serializes");
    let mut tx = pool.begin().await?;
    // Serialize registrations per name so two writers can't both pick max+1.
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended('foreman.workflow:' || $1, 0))")
        .bind(&wf.name)
        .execute(&mut *tx)
        .await?;

    if let Some(row) = sqlx::query("SELECT id, version FROM workflows WHERE name = $1 AND spec_hash = $2")
        .bind(&wf.name)
        .bind(&hash)
        .fetch_optional(&mut *tx)
        .await?
    {
        tx.commit().await?;
        return Ok(Registered { id: row.get("id"), version: row.get("version"), created: false });
    }

    let row = sqlx::query(
        "INSERT INTO workflows (name, version, spec, source, spec_hash)
         SELECT $1, coalesce(max(version), 0) + 1, $2, $3, $4 FROM workflows WHERE name = $1
         RETURNING id, version",
    )
    .bind(&wf.name)
    .bind(&spec)
    .bind(source)
    .bind(&hash)
    .fetch_one(&mut *tx)
    .await?;
    tx.commit().await?;
    let reg = Registered { id: row.get("id"), version: row.get("version"), created: true };
    tracing::info!(workflow = %wf.name, version = reg.version, source, "registered workflow");
    Ok(reg)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hash_is_stable_and_content_sensitive() {
        let a = Workflow::from_yaml("name: h\nsteps:\n  - {id: a, kind: x.y, with: {b: 1, a: 2}}\n").unwrap();
        let b = Workflow::from_yaml("name: h\nsteps:\n  - {id: a, kind: x.y, with: {a: 2, b: 1}}\n").unwrap();
        let c = Workflow::from_yaml("name: h\nsteps:\n  - {id: a, kind: x.z}\n").unwrap();
        assert_eq!(spec_hash(&a), spec_hash(&b), "key order must not matter");
        assert_ne!(spec_hash(&a), spec_hash(&c));
    }

    #[test]
    fn migrations_are_embedded() {
        assert!(MIGRATOR.iter().count() >= 1);
    }
}
