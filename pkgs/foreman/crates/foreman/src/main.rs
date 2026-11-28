//! `foreman`: one binary for the server, (from M1) the worker, and the CLI,
//! the same shape as nixcfg-mcp.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

use anyhow::{Context, Result};
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use clap::{Parser, Subcommand};
use foreman_core::Workflow;
use foreman_store::sqlx::PgPool;

const DEFAULT_DB: &str = "postgres:///foreman?host=/run/postgresql";

#[derive(Parser)]
#[command(version, about = "Agent-driven workflow engine")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Run the API server (and, from M1, the engine loop).
    Serve {
        #[arg(long, env = "FOREMAN_LISTEN", default_value = "127.0.0.1:8470")]
        listen: SocketAddr,
        #[arg(long, env = "FOREMAN_DATABASE_URL", default_value = DEFAULT_DB)]
        database_url: String,
        /// Apply pending migrations before serving.
        #[arg(long, env = "FOREMAN_MIGRATE", default_value_t = true, action = clap::ArgAction::Set)]
        migrate: bool,
    },
    /// Apply pending database migrations and exit.
    Migrate {
        #[arg(long, env = "FOREMAN_DATABASE_URL", default_value = DEFAULT_DB)]
        database_url: String,
    },
    /// Parse and validate workflow files; prints every problem found.
    Validate {
        #[arg(required = true)]
        files: Vec<PathBuf>,
    },
    /// Validate workflow files and store them as new versions (unchanged
    /// specs keep their version).
    Register {
        #[arg(required = true)]
        files: Vec<PathBuf>,
        #[arg(long, env = "FOREMAN_DATABASE_URL", default_value = DEFAULT_DB)]
        database_url: String,
    },
    /// Print the JSON Schema of the workflow YAML format.
    Schema,
}

fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_env("FOREMAN_LOG").unwrap_or_else(|_| "info".into()),
        )
        .with_writer(std::io::stderr)
        .init();

    let cli = Cli::parse();
    let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
    match rt.block_on(run(cli.command)) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("error: {e:#}");
            ExitCode::FAILURE
        }
    }
}

async fn run(cmd: Command) -> Result<ExitCode> {
    match cmd {
        Command::Serve { listen, database_url, migrate } => {
            let pool = foreman_store::connect(&database_url, 16).await.context("connecting to postgres")?;
            if migrate {
                foreman_store::migrate(&pool).await.context("migrating")?;
            }
            serve(listen, pool).await?;
            Ok(ExitCode::SUCCESS)
        }
        Command::Migrate { database_url } => {
            let pool = foreman_store::connect(&database_url, 1).await.context("connecting to postgres")?;
            foreman_store::migrate(&pool).await.context("migrating")?;
            eprintln!("migrations applied");
            Ok(ExitCode::SUCCESS)
        }
        Command::Validate { files } => {
            let mut ok = true;
            for f in &files {
                match load(f) {
                    Ok(wf) => println!("{}: ok ({}, {} steps)", f.display(), wf.name, wf.all_steps().count()),
                    Err(e) => {
                        ok = false;
                        println!("{}: {e:#}", f.display());
                    }
                }
            }
            Ok(if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE })
        }
        Command::Register { files, database_url } => {
            // Validate everything first so a bad file registers nothing.
            let wfs = files.iter().map(|f| load(f).map(|wf| (f, wf))).collect::<Result<Vec<_>>>()?;
            let pool = foreman_store::connect(&database_url, 2).await.context("connecting to postgres")?;
            for (f, wf) in wfs {
                let source = format!("yaml:{}", f.display());
                let reg = foreman_store::register_workflow(&pool, &wf, &source).await?;
                let what = if reg.created { "registered" } else { "unchanged" };
                println!("{}: {what} v{}", wf.name, reg.version);
            }
            Ok(ExitCode::SUCCESS)
        }
        Command::Schema => {
            println!("{}", serde_json::to_string_pretty(&Workflow::json_schema())?);
            Ok(ExitCode::SUCCESS)
        }
    }
}

fn load(path: &PathBuf) -> Result<Workflow> {
    let src = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    Ok(Workflow::from_yaml(&src)?)
}

async fn serve(listen: SocketAddr, pool: PgPool) -> Result<()> {
    // No auth yet (M1 adds the principal/scope middleware), so the default
    // bind is loopback; nginx in front decides who can reach it.
    let app = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/readyz", get(readyz))
        .route("/api/v1/version", get(version))
        .with_state(pool);

    let listener = tokio::net::TcpListener::bind(listen).await.with_context(|| format!("binding {listen}"))?;
    tracing::info!(%listen, "foreman serving");
    axum::serve(listener, app).with_graceful_shutdown(shutdown()).await?;
    Ok(())
}

async fn readyz(State(pool): State<PgPool>) -> (StatusCode, &'static str) {
    match foreman_store::ready(&pool).await {
        Ok(true) => (StatusCode::OK, "ready"),
        Ok(false) => (StatusCode::SERVICE_UNAVAILABLE, "migrations pending"),
        Err(e) => {
            tracing::warn!(error = %e, "readiness check failed");
            (StatusCode::SERVICE_UNAVAILABLE, "database unavailable")
        }
    }
}

async fn version() -> Json<serde_json::Value> {
    Json(serde_json::json!({ "name": "foreman", "version": env!("CARGO_PKG_VERSION") }))
}

async fn shutdown() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    let term = async {
        if let Ok(mut s) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            s.recv().await;
        }
    };
    tokio::select! { () = ctrl_c => {}, () = term => {} }
    tracing::info!("shutting down");
}
