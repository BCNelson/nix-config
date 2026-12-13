//! Shared server state.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result};
use sqlx::{PgPool, Row};
use tokio::sync::RwLock;

use crate::catalog::{self, Catalog, CatalogFile, Shape, ViewSpec};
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
    /// Saved views, from the catalog files (reviewed in the repo, not proposals).
    pub views: BTreeMap<String, ViewSpec>,
    catalog: RwLock<(u64, Arc<Catalog>, Arc<String>)>,
}

pub type App = Arc<Inner>;

impl Inner {
    pub fn new(pool: PgPool, embedder: Embedder, sandbox: Sandbox, llm: Option<Llm>, stores: Stores, public_host: Option<String>, views: BTreeMap<String, ViewSpec>) -> App {
        Arc::new(Inner { pool, embedder, sandbox, llm, stores, public_host, views, catalog: RwLock::new((0, Arc::new(Catalog::default()), Arc::new(String::new()))) })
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
        let dts = catalog::typescript(&cat, &self.views);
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

    // Builtins that left the files: types go once no node has them; traits
    // go once no remaining type or trait builds on them (repeat for chains).
    let trait_names: Vec<String> = files.iter().flat_map(|f| f.traits.keys().cloned()).collect();
    let type_names: Vec<String> = files.iter().flat_map(|f| f.types.keys().cloned()).collect();
    let mut tx = pool.begin().await?;
    let mut gone: Vec<String> = sqlx::query("DELETE FROM types WHERE origin = 'builtin' AND NOT (name = ANY($1)) AND NOT EXISTS (SELECT 1 FROM nodes WHERE nodes.type = types.name) RETURNING name")
        .bind(&type_names)
        .fetch_all(&mut *tx)
        .await?
        .iter()
        .map(|r| r.get("name"))
        .collect();
    loop {
        let rows = sqlx::query(
            "DELETE FROM traits WHERE origin = 'builtin' AND NOT (name = ANY($1))
               AND NOT EXISTS (SELECT 1 FROM types t WHERE t.definition->'traits' ? traits.name)
               AND NOT EXISTS (SELECT 1 FROM traits t2 WHERE t2.name <> traits.name AND t2.definition->'traits' ? traits.name)
             RETURNING name",
        )
        .bind(&trait_names)
        .fetch_all(&mut *tx)
        .await?;
        if rows.is_empty() {
            break;
        }
        gone.extend(rows.iter().map(|r| r.get::<String, _>("name")));
    }
    // Belt and braces: the result must compose, or nothing is removed.
    let cat = match load_catalog_from(&mut tx).await {
        Ok(c) => c,
        Err(e) => {
            tx.rollback().await?;
            tracing::error!("catalog cleanup skipped: {e:#}");
            let mut tx = pool.begin().await?;
            if let Ok(cat) = load_catalog_from(&mut tx).await {
                relabel(&mut tx, &cat).await?;
            }
            tx.commit().await?;
            return Ok(());
        }
    };
    for g in &gone {
        tracing::info!("removed builtin catalog entry {g} (no longer in the catalog files, unused)");
    }
    relabel(&mut tx, &cat).await?;
    tx.commit().await?;
    Ok(())
}

/// Keep every node's labels equal to its type's traits plus its extra traits
/// (extra traits that no longer exist are dropped).
async fn relabel(tx: &mut sqlx::Transaction<'_, sqlx::Postgres>, cat: &Catalog) -> Result<()> {
    let rows = sqlx::query("SELECT id, type, extra_traits, labels FROM nodes WHERE deleted_at IS NULL").fetch_all(&mut **tx).await?;
    let mut n = 0;
    for r in rows {
        let ty: String = r.get("type");
        let extra: Vec<String> = r.get::<Vec<String>, _>("extra_traits").into_iter().filter(|t| cat.traits.contains_key(t)).collect();
        let Ok(c) = cat.compose(&ty, &extra) else { continue };
        if c.labels != r.get::<Vec<String>, _>("labels") {
            sqlx::query("UPDATE nodes SET labels = $2, extra_traits = $3 WHERE id = $1").bind(r.get::<uuid::Uuid, _>("id")).bind(&c.labels).bind(&extra).execute(&mut **tx).await?;
            n += 1;
        }
    }
    if n > 0 {
        tracing::info!("relabelled {n} nodes after a catalog change");
    }
    Ok(())
}

async fn load_catalog_from(tx: &mut sqlx::Transaction<'_, sqlx::Postgres>) -> Result<Catalog> {
    let mut traits = BTreeMap::new();
    for r in sqlx::query("SELECT name, definition FROM traits").fetch_all(&mut **tx).await? {
        traits.insert(r.get::<String, _>("name"), serde_json::from_value::<Shape>(r.get("definition"))?);
    }
    let mut types = BTreeMap::new();
    for r in sqlx::query("SELECT name, definition FROM types").fetch_all(&mut **tx).await? {
        types.insert(r.get::<String, _>("name"), serde_json::from_value::<Shape>(r.get("definition"))?);
    }
    Catalog::build(traits, types).map_err(|e| anyhow::anyhow!("stored catalog does not compose:\n  {}", e.join("\n  ")))
}

/// Saved views from the catalog files (later files override earlier ones).
pub fn load_views(paths: &[PathBuf]) -> Result<BTreeMap<String, ViewSpec>> {
    let mut views = BTreeMap::new();
    for f in read_catalog_files(paths)? {
        views.extend(f.views);
    }
    Ok(views)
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
