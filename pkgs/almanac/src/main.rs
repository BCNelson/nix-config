//! almanac: a personal knowledge graph over MCP.
//!
//!   almanac serve                  HTTP + MCP server, embedding worker
//!   almanac migrate                apply database migrations
//!   almanac bridge --url ...       stdio MCP -> HTTP, token from a file
//!   almanac proposals ...          review catalog proposals (human-only)
//!   almanac catalog check|typescript

mod admin;
mod app;
mod bridge;
mod catalog;
mod changeset;
mod docs;
mod documents;
mod embed;
mod graph;
mod librarian;
mod mcp;
mod oauth;
mod sandbox;
mod search;
mod stores;
mod views;
mod web;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use axum::Router;
use axum::routing::get;
use clap::{Parser, Subcommand};
use serde_json::{Map, Value};
use sqlx::Row;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};

#[derive(Parser)]
#[command(name = "almanac", version, about = "Personal knowledge graph over MCP")]
struct Cli {
    /// e.g. postgres:///almanac?host=/run/postgresql
    #[arg(long, env = "ALMANAC_DATABASE_URL", global = true, default_value = "postgres:///almanac?host=/run/postgresql")]
    database_url: String,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Parser)]
struct ServeArgs {
    #[arg(long, env = "ALMANAC_LISTEN", default_value = "127.0.0.1:8099")]
    listen: String,
    /// File holding the bearer token MCP clients must present. Without it the
    /// endpoint is open (only for local testing).
    #[arg(long, env = "ALMANAC_TOKEN_FILE")]
    token_file: Option<PathBuf>,
    /// Public host name (accepted in the Host header).
    #[arg(long, env = "ALMANAC_PUBLIC_HOST")]
    public_host: Option<String>,
    /// Turn on OAuth for remote MCP clients (claude.ai, Claude Duet) with this
    /// issuer, the public origin, e.g. https://almanac.example. /oauth/authorize
    /// must then be behind forward auth (X-Authentik-Username).
    #[arg(long, env = "ALMANAC_OAUTH_ISSUER")]
    oauth_issuer: Option<String>,
    /// Redirect URIs OAuth clients may register, comma-separated; `loopback`
    /// allows http://localhost and 127.0.0.1 on any port (Claude Code).
    #[arg(long, env = "ALMANAC_OAUTH_REDIRECTS", value_delimiter = ',', default_value = "https://claude.ai/api/mcp/auth_callback,https://claude.com/api/mcp/auth_callback,loopback")]
    oauth_redirects: Vec<String>,
    /// Extra catalog JSON files, colon-separated, merged over the bundled one.
    #[arg(long, env = "ALMANAC_CATALOG", value_delimiter = ':')]
    catalog: Vec<PathBuf>,
    #[arg(long, env = "ALMANAC_STATE_DIR", default_value = "/var/lib/almanac")]
    state_dir: PathBuf,

    #[arg(long, env = "ALMANAC_OLLAMA_URL", default_value = "http://127.0.0.1:11434")]
    ollama_url: String,
    #[arg(long, env = "ALMANAC_EMBED_MODEL", default_value = "nomic-embed-text")]
    embed_model: String,
    /// Must match the vector(N) column in the migrations.
    #[arg(long, env = "ALMANAC_EMBED_DIMS", default_value_t = 768)]
    embed_dims: usize,
    /// nomic-embed-text is trained with these task prefixes.
    #[arg(long, env = "ALMANAC_EMBED_DOC_PREFIX", default_value = "search_document: ")]
    embed_doc_prefix: String,
    #[arg(long, env = "ALMANAC_EMBED_QUERY_PREFIX", default_value = "search_query: ")]
    embed_query_prefix: String,

    /// OpenAI-compatible base URL for the librarian (without /v1). Unset: ask/remember are disabled.
    #[arg(long, env = "ALMANAC_LLM_URL")]
    llm_url: Option<String>,
    #[arg(long, env = "ALMANAC_LLM_KEY_FILE")]
    llm_key_file: Option<PathBuf>,
    #[arg(long, env = "ALMANAC_LLM_MODEL", default_value = "gemma4:12b")]
    llm_model: String,
    /// JSON object merged into every chat request, e.g. {"reasoning_effort":"none"}.
    #[arg(long, env = "ALMANAC_LLM_EXTRA", default_value = "{}")]
    llm_extra: String,
    #[arg(long, env = "ALMANAC_LLM_MAX_STEPS", default_value_t = 10)]
    llm_max_steps: usize,

    /// JSON list of document stores ({kind: fs|paperless, name, ...}); see src/stores.rs.
    #[arg(long, env = "ALMANAC_STORES")]
    stores: Option<PathBuf>,
    /// Store that uploads go to when none is named (default: the first that accepts uploads).
    #[arg(long, env = "ALMANAC_DEFAULT_STORE")]
    default_store: Option<String>,

    #[arg(long, env = "ALMANAC_DENO", default_value = "deno")]
    deno: PathBuf,
    #[arg(long, env = "ALMANAC_RUN_TIMEOUT_SECS", default_value_t = 20)]
    run_timeout_secs: u64,
    #[arg(long, env = "ALMANAC_SANDBOX_MEMORY_MB", default_value_t = 256)]
    sandbox_memory_mb: u32,
    #[arg(long, env = "ALMANAC_SESSION_IDLE_MINS", default_value_t = 30)]
    session_idle_mins: u64,
}

#[derive(Subcommand)]
enum Cmd {
    Serve(Box<ServeArgs>),
    Migrate {
        #[arg(long, env = "ALMANAC_CATALOG", value_delimiter = ':')]
        catalog: Vec<PathBuf>,
    },
    Bridge {
        #[arg(long, env = "ALMANAC_URL")]
        url: String,
        #[arg(long, env = "ALMANAC_TOKEN_FILE")]
        token_file: Option<PathBuf>,
    },
    /// Review catalog proposals made by agents.
    Proposals {
        #[command(subcommand)]
        action: ProposalCmd,
    },
    /// Check catalog files, or print the SDK's TypeScript declarations.
    Catalog {
        #[command(subcommand)]
        action: CatalogCmd,
    },
}

#[derive(Subcommand)]
enum ProposalCmd {
    List {
        #[arg(long, default_value = "pending")]
        status: String,
    },
    Approve { id: uuid::Uuid },
    Reject { id: uuid::Uuid },
}

#[derive(Subcommand)]
enum CatalogCmd {
    Check { files: Vec<PathBuf> },
    Typescript { files: Vec<PathBuf> },
}

async fn pool(url: &str, max: u32) -> Result<sqlx::PgPool> {
    let opts: PgConnectOptions = url.parse().context("database url")?;
    PgPoolOptions::new().max_connections(max).acquire_timeout(Duration::from_secs(10)).connect_with(opts).await.context("connecting to postgres")
}

async fn migrate(pool: &sqlx::PgPool, catalog: &[PathBuf]) -> Result<()> {
    sqlx::migrate!("./migrations").run(pool).await.context("migrations")?;
    app::seed_catalog(pool, catalog).await
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt().with_env_filter(tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "info,sqlx=warn".into())).with_writer(std::io::stderr).init();
    let cli = Cli::parse();
    match cli.cmd {
        Cmd::Serve(a) => serve(&cli.database_url, *a).await,
        Cmd::Migrate { catalog } => {
            let p = pool(&cli.database_url, 2).await?;
            migrate(&p, &catalog).await?;
            sqlx::query("SELECT pg_notify('almanac_catalog', '')").execute(&p).await?;
            println!("migrated");
            Ok(())
        }
        Cmd::Bridge { url, token_file } => bridge::run(url, token_file).await,
        Cmd::Proposals { action } => proposals(&cli.database_url, action).await,
        Cmd::Catalog { action } => {
            let (files, ts) = match action {
                CatalogCmd::Check { files } => (files, false),
                CatalogCmd::Typescript { files } => (files, true),
            };
            let cat = catalog::Catalog::from_files(&app::read_catalog_files(&files)?).map_err(|e| anyhow::anyhow!("catalog does not compose:\n  {}", e.join("\n  ")))?;
            if ts {
                print!("{}", catalog::typescript(&cat, &app::load_views(&files)?));
            } else {
                print!("{}", cat.outline());
            }
            Ok(())
        }
    }
}

async fn serve(db: &str, a: ServeArgs) -> Result<()> {
    let pool = pool(db, 16).await?;
    migrate(&pool, &a.catalog).await?;
    let token = match &a.token_file {
        Some(p) => Some(Arc::new(std::fs::read_to_string(p).with_context(|| format!("reading {}", p.display()))?.trim().to_owned())),
        None => {
            tracing::warn!("no ALMANAC_TOKEN_FILE: the MCP endpoint is unauthenticated");
            None
        }
    };
    let embedder = embed::Embedder::new(a.ollama_url.clone(), a.embed_model.clone(), a.embed_dims, a.embed_doc_prefix.clone(), a.embed_query_prefix.clone());
    let sandbox = sandbox::Sandbox::new(sandbox::SandboxConfig {
        deno: a.deno.clone(),
        state_dir: a.state_dir.clone(),
        timeout: Duration::from_secs(a.run_timeout_secs),
        memory_mb: a.sandbox_memory_mb,
        idle: Duration::from_secs(a.session_idle_mins * 60),
    })?;
    let llm = match &a.llm_url {
        Some(url) => {
            let key = match &a.llm_key_file {
                Some(p) => Some(std::fs::read_to_string(p).with_context(|| format!("reading {}", p.display()))?.trim().to_owned()),
                None => None,
            };
            let extra: Map<String, Value> = serde_json::from_str(&a.llm_extra).context("ALMANAC_LLM_EXTRA must be a JSON object")?;
            Some(librarian::Llm::new(url.clone(), key, a.llm_model.clone(), extra, a.llm_max_steps))
        }
        None => {
            tracing::warn!("no ALMANAC_LLM_URL: ask/remember are disabled");
            None
        }
    };
    let stores = stores::Stores::load(a.stores.as_deref(), a.default_store.clone())?;
    if !stores.map.is_empty() {
        tracing::info!("document stores: {}", stores.map.keys().cloned().collect::<Vec<_>>().join(", "));
    }
    let views = app::load_views(&a.catalog)?;
    let app = app::Inner::new(pool.clone(), embedder.clone(), sandbox.clone(), llm, stores, a.public_host.clone(), views);
    app.reload_catalog().await?;

    tokio::spawn(embed::worker(pool.clone(), embedder));
    tokio::spawn(sandbox.reaper());
    tokio::spawn(documents::worker(app.clone()));
    tokio::spawn(views::migrate(app.clone()));
    // `almanac proposals approve` (another process) NOTIFYs; reload then.
    {
        let app = app.clone();
        let pool = pool.clone();
        tokio::spawn(async move {
            loop {
                let mut l = match sqlx::postgres::PgListener::connect_with(&pool).await {
                    Ok(l) => l,
                    Err(e) => {
                        tracing::warn!("catalog listener: {e:#}");
                        tokio::time::sleep(Duration::from_secs(30)).await;
                        continue;
                    }
                };
                if l.listen("almanac_catalog").await.is_err() {
                    tokio::time::sleep(Duration::from_secs(30)).await;
                    continue;
                }
                while l.recv().await.is_ok() {
                    match app.reload_catalog().await {
                        Ok(()) => tracing::info!("catalog reloaded"),
                        Err(e) => tracing::error!("catalog reload failed (keeping the old one): {e:#}"),
                    }
                }
            }
        });
    }

    let oauth = a.oauth_issuer.as_deref().map(|i| oauth::OAuth::new(i, &a.oauth_redirects));
    if let Some(o) = &oauth {
        tracing::info!("oauth enabled, issuer {}", o.issuer);
        tokio::spawn(oauth::janitor(pool.clone()));
    }

    let ready_pool = pool.clone();
    let router = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route(
            "/readyz",
            get(move || {
                let p = ready_pool.clone();
                async move {
                    match sqlx::query("SELECT 1").execute(&p).await {
                        Ok(_) => (axum::http::StatusCode::OK, "ready"),
                        Err(_) => (axum::http::StatusCode::SERVICE_UNAVAILABLE, "database unavailable"),
                    }
                }
            }),
        )
        .merge(web::router(&app, token.clone()))
        .merge(mcp::router(&app, mcp::Auth { token, oauth: oauth.clone(), pool: pool.clone() }));
    let router = match &oauth {
        Some(o) => router.merge(oauth::router(pool.clone(), o.clone())),
        None => router,
    };
    let listener = tokio::net::TcpListener::bind(&a.listen).await.with_context(|| format!("binding {}", a.listen))?;
    tracing::info!("almanac listening on {}", a.listen);
    axum::serve(listener, router)
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    Ok(())
}

async fn proposals(db: &str, action: ProposalCmd) -> Result<()> {
    let p = pool(db, 2).await?;
    match action {
        ProposalCmd::List { status } => {
            let rows = sqlx::query("SELECT id, kind, name, definition, rationale, proposed_by, status, created_at FROM proposals WHERE $1 = 'all' OR status = $1 ORDER BY created_at")
                .bind(&status)
                .fetch_all(&p)
                .await?;
            if rows.is_empty() {
                println!("no {status} proposals");
            }
            for r in rows {
                println!(
                    "{} [{}] {} {} by {} at {}\n  why: {}\n  {}\n",
                    r.get::<uuid::Uuid, _>("id"),
                    r.get::<String, _>("status"),
                    r.get::<String, _>("kind"),
                    r.get::<String, _>("name"),
                    r.get::<String, _>("proposed_by"),
                    r.get::<chrono::DateTime<chrono::Utc>, _>("created_at").format("%Y-%m-%d %H:%M"),
                    r.get::<String, _>("rationale"),
                    serde_json::to_string_pretty(&r.get::<Value, _>("definition"))?.replace('\n', "\n  "),
                );
            }
        }
        ProposalCmd::Approve { id } => {
            let mut tx = p.begin().await?;
            let r = sqlx::query("SELECT kind, name, definition FROM proposals WHERE id = $1 AND status = 'pending' FOR UPDATE").bind(id).fetch_optional(&mut *tx).await?;
            let Some(r) = r else { bail!("no pending proposal {id}") };
            let kind: String = r.get("kind");
            let name: String = r.get("name");
            let table = if kind == "trait" { "traits" } else { "types" };
            sqlx::query(sqlx::AssertSqlSafe(format!("INSERT INTO {table} (name, definition, origin) VALUES ($1, $2, 'proposal')"))).bind(&name).bind(r.get::<Value, _>("definition")).execute(&mut *tx).await?;
            sqlx::query("UPDATE proposals SET status = 'approved', decided_at = now() WHERE id = $1").bind(id).execute(&mut *tx).await?;
            // Refuse to commit a catalog that no longer composes.
            let cat_ok = {
                let mut traits = std::collections::BTreeMap::new();
                for r in sqlx::query("SELECT name, definition FROM traits").fetch_all(&mut *tx).await? {
                    traits.insert(r.get::<String, _>("name"), serde_json::from_value::<catalog::Shape>(r.get("definition"))?);
                }
                let mut types = std::collections::BTreeMap::new();
                for r in sqlx::query("SELECT name, definition FROM types").fetch_all(&mut *tx).await? {
                    types.insert(r.get::<String, _>("name"), serde_json::from_value::<catalog::Shape>(r.get("definition"))?);
                }
                catalog::Catalog::build(traits, types)
            };
            if let Err(e) = cat_ok {
                bail!("approving it would break the catalog:\n  {}", e.join("\n  "));
            }
            sqlx::query("SELECT pg_notify('almanac_catalog', '')").execute(&mut *tx).await?;
            tx.commit().await?;
            println!("approved {kind} {name}");
        }
        ProposalCmd::Reject { id } => {
            let n = sqlx::query("UPDATE proposals SET status = 'rejected', decided_at = now() WHERE id = $1 AND status = 'pending'").bind(id).execute(&p).await?.rows_affected();
            if n == 0 {
                bail!("no pending proposal {id}");
            }
            println!("rejected {id}");
        }
    }
    Ok(())
}
