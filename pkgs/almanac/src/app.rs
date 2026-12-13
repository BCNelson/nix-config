//! Shared server state.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result};
use sqlx::{PgPool, Row};
use tokio::sync::RwLock;

use crate::catalog::{self, Catalog, CatalogFile, Shape};
use crate::embed::Embedder;
use crate::librarian::Llm;
use crate::sandbox::Sandbox;
use crate::stores::Stores;

pub struct Inner {
    pub pool: PgPool,
    pub embedder: Embedder,
    pub sandbox: Sandbox,
    pub llm: Option<Llm>,
    pub stores: Stores,
    pub public_host: Option<String>,
    catalog: RwLock<(u64, Arc<Catalog>, Arc<String>)>,
}

pub type App = Arc<Inner>;

impl Inner {
    pub fn new(pool: PgPool, embedder: Embedder, sandbox: Sandbox, llm: Option<Llm>, stores: Stores, public_host: Option<String>) -> App {
        Arc::new(Inner { pool, embedder, sandbox, llm, stores, public_host, catalog: RwLock::new((0, Arc::new(Catalog::default()), Arc::new(String::new()))) })
    }

    pub async fn catalog(&self) -> Arc<Catalog> {
        self.catalog.read().await.1.clone()
    }

    /// (version, TypeScript declarations for the current catalog).
    pub async fn dts(&self) -> (u64, Arc<String>) {
        let g = self.catalog.read().await;
        (g.0, g.2.clone())
    }

    pub async fn reload_catalog(&self) -> Result<()> {
        let cat = load_catalog(&self.pool).await?;
        let dts = catalog::typescript(&cat);
        let mut g = self.catalog.write().await;
        *g = (g.0 + 1, Arc::new(cat), Arc::new(dts));
        Ok(())
    }
}

pub fn read_catalog_files(paths: &[PathBuf]) -> Result<Vec<CatalogFile>> {
    let mut files = vec![serde_json::from_str::<CatalogFile>(include_str!("../catalog/core.json")).context("bundled catalog")?];
    for p in paths {
        let text = std::fs::read_to_string(p).with_context(|| format!("reading {}", p.display()))?;
        files.push(serde_json::from_str(&text).with_context(|| format!("parsing {}", p.display()))?);
    }
    Ok(files)
}

/// Write the builtin catalog (bundled + configured files) into the database,
/// without touching entries that came from approved proposals.
pub async fn seed_catalog(pool: &PgPool, paths: &[PathBuf]) -> Result<()> {
    let files = read_catalog_files(paths)?;
    // Fail before writing anything if the files do not compose on their own.
    Catalog::from_files(&files).map_err(|e| anyhow::anyhow!("catalog does not compose:\n  {}", e.join("\n  ")))?;
    let mut tx = pool.begin().await?;
    for f in &files {
        for (table, entries) in [("traits", &f.traits), ("types", &f.types)] {
            for (name, shape) in entries {
                sqlx::query(sqlx::AssertSqlSafe(format!(
                    "INSERT INTO {table} (name, definition, origin) VALUES ($1, $2, 'builtin')
                     ON CONFLICT (name) DO UPDATE SET definition = EXCLUDED.definition, updated_at = now()
                      WHERE {table}.origin = 'builtin' AND {table}.definition IS DISTINCT FROM EXCLUDED.definition"
                )))
                .bind(name)
                .bind(serde_json::to_value(shape)?)
                .execute(&mut *tx)
                .await?;
            }
        }
    }
    tx.commit().await?;
    Ok(())
}

pub async fn load_catalog(pool: &PgPool) -> Result<Catalog> {
    let mut traits = BTreeMap::new();
    for r in sqlx::query("SELECT name, definition FROM traits").fetch_all(pool).await? {
        traits.insert(r.get::<String, _>("name"), serde_json::from_value::<Shape>(r.get("definition"))?);
    }
    let mut types = BTreeMap::new();
    for r in sqlx::query("SELECT name, definition FROM types").fetch_all(pool).await? {
        types.insert(r.get::<String, _>("name"), serde_json::from_value::<Shape>(r.get("definition"))?);
    }
    Catalog::build(traits, types).map_err(|e| anyhow::anyhow!("stored catalog does not compose:\n  {}", e.join("\n  ")))
}
