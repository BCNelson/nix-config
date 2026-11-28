//! `foreman`: one binary for the server (API, UI, MCP, engine), the worker,
//! and the operator CLI — the same shape as nixcfg-mcp.

use foreman::{api, app};

use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};
use foreman_core::Workflow;
use foreman_engine::{EngineConfig, Notifier, TriggerOpts};
use foreman_store::sqlx::PgPool;
use foreman_worker::{Config, Worker};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

const DEFAULT_DB: &str = "postgres:///foreman?host=/run/postgresql";

#[derive(Parser)]
#[command(version, about = "Agent-driven workflow engine")]
struct Cli {
    #[arg(long, global = true, env = "FOREMAN_DATABASE_URL", default_value = DEFAULT_DB)]
    database_url: String,
    /// JSON config (connections, environments, webhooks, OIDC, worker).
    #[arg(long, global = true, env = "FOREMAN_CONFIG")]
    config: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Run the API server, web UI, MCP endpoints and the engine loop.
    Serve {
        #[arg(long, env = "FOREMAN_LISTEN", default_value = "127.0.0.1:8470")]
        listen: SocketAddr,
        /// Apply pending migrations before serving.
        #[arg(long, env = "FOREMAN_MIGRATE", default_value_t = true, action = clap::ArgAction::Set)]
        migrate: bool,
        /// Also run a worker in this process (single-unit setups, tests).
        #[arg(long, env = "FOREMAN_WITH_WORKER")]
        with_worker: bool,
        /// Register these workflow files (or directories of *.yaml) at start.
        #[arg(long = "workflows", env = "FOREMAN_WORKFLOWS", value_delimiter = ':')]
        workflows: Vec<PathBuf>,
        /// TESTING ONLY: treat every browser request as an admin.
        #[arg(long, hide = true, env = "FOREMAN_INSECURE_DEV_LOGIN")]
        insecure_dev_login: bool,
    },
    /// Run a worker: claim tasks for its tags and execute them.
    Worker {
        #[arg(long, env = "FOREMAN_WORKER_NAME")]
        name: Option<String>,
    },
    /// Apply pending database migrations and exit.
    Migrate,
    /// Parse and validate workflow files; prints every problem found.
    Validate {
        #[arg(required = true)]
        files: Vec<PathBuf>,
    },
    /// Validate workflow files and store them as new versions.
    Register {
        #[arg(required = true)]
        files: Vec<PathBuf>,
    },
    /// Print the JSON Schema of the workflow YAML format.
    Schema,
    /// Start a run (as `cli`, with host access standing in for a human).
    Trigger {
        workflow: String,
        /// Run input as JSON.
        #[arg(long, default_value = "{}")]
        input: String,
    },
    /// Show recent runs, or one run with its steps.
    Runs {
        run: Option<uuid::Uuid>,
        #[arg(long)]
        workflow: Option<String>,
    },
    /// List open approvals.
    Approvals,
    /// Resolve an approval from the host (host access stands in for the
    /// human; the web UI is the normal path).
    Approve {
        id: uuid::Uuid,
        #[arg(long, default_value = "approve")]
        action: String,
        #[arg(long, default_value = "")]
        note: String,
    },
    /// Manage API tokens.
    Token {
        #[command(subcommand)]
        action: TokenCmd,
    },
}

#[derive(Subcommand)]
enum TokenCmd {
    /// Create a token; the secret is printed once.
    Create {
        #[arg(long)]
        name: String,
        /// e.g. workflow:flake-bump-fix:trigger (repeatable)
        #[arg(long = "scope", required = true)]
        scopes: Vec<String>,
        /// e.g. 90d
        #[arg(long)]
        expires_in: Option<String>,
    },
    List,
    Revoke {
        id: uuid::Uuid,
    },
}

fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_env("FOREMAN_LOG").unwrap_or_else(|_| "info".into()))
        .with_writer(std::io::stderr)
        .init();
    let cli = Cli::parse();
    let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
    match rt.block_on(run(cli)) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("error: {e:#}");
            ExitCode::FAILURE
        }
    }
}

fn load_config(path: Option<&std::path::Path>) -> Result<Config> {
    Config::load(path).map_err(anyhow::Error::msg)
}

fn engine_config(cfg: &Config) -> Result<EngineConfig> {
    let mut e = EngineConfig::default();
    if let Some(b) = &cfg.base_url {
        e.base_url.clone_from(b);
    }
    if let Some(name) = cfg.notify.as_ref().and_then(|n| n.ntfy.as_deref()) {
        let c = cfg.connection(name).map_err(anyhow::Error::msg)?;
        e.notifier = Notifier { ntfy_url: c.url.clone(), ntfy_token: c.secret().context("reading ntfy token")? };
    }
    Ok(e)
}

/// `files` may name directories: every *.yaml/*.yml inside is loaded.
fn expand(files: &[PathBuf]) -> Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    for f in files {
        if f.is_dir() {
            let mut entries: Vec<PathBuf> = std::fs::read_dir(f)?
                .filter_map(|e| e.ok().map(|e| e.path()))
                .filter(|p| p.extension().is_some_and(|e| e == "yaml" || e == "yml"))
                .collect();
            entries.sort();
            out.extend(entries);
        } else {
            out.push(f.clone());
        }
    }
    Ok(out)
}

fn load(path: &std::path::Path) -> Result<Workflow> {
    let src = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    let wf = Workflow::from_yaml(&src)?;
    api::check_kinds(&wf).map_err(anyhow::Error::msg)?;
    Ok(wf)
}

async fn register_files(pool: &PgPool, files: &[PathBuf]) -> Result<()> {
    let wfs = expand(files)?.into_iter().map(|f| load(&f).map(|wf| (f, wf))).collect::<Result<Vec<_>>>()?;
    for (f, wf) in wfs {
        let reg = foreman_store::register_workflow(pool, &wf, &format!("yaml:{}", f.display())).await?;
        println!("{}: {} v{}", wf.name, if reg.created { "registered" } else { "unchanged" }, reg.version);
    }
    foreman_store::sqlx::query("SELECT pg_notify('foreman_workflows', 'cli')").execute(pool).await?;
    Ok(())
}

async fn run(cli: Cli) -> Result<ExitCode> {
    let cfg_path = cli.config.as_deref();
    match cli.command {
        Command::Validate { files } => {
            let mut ok = true;
            for f in expand(&files)? {
                match load(&f) {
                    Ok(wf) => println!("{}: ok ({}, {} steps)", f.display(), wf.name, wf.all_steps().count()),
                    Err(e) => {
                        ok = false;
                        println!("{}: {e:#}", f.display());
                    }
                }
            }
            Ok(if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE })
        }
        Command::Schema => {
            println!("{}", serde_json::to_string_pretty(&Workflow::json_schema())?);
            Ok(ExitCode::SUCCESS)
        }
        cmd => {
            let pool = foreman_store::connect(&cli.database_url, 20).await.context("connecting to postgres")?;
            run_db(cmd, pool, cfg_path).await
        }
    }
}

async fn run_db(cmd: Command, pool: PgPool, cfg_path: Option<&std::path::Path>) -> Result<ExitCode> {
    match cmd {
        Command::Migrate => {
            foreman_store::migrate(&pool).await.context("migrating")?;
            eprintln!("migrations applied");
        }
        Command::Register { files } => register_files(&pool, &files).await?,
        Command::Serve { listen, migrate, with_worker, workflows, insecure_dev_login } => {
            if migrate {
                foreman_store::migrate(&pool).await.context("migrating")?;
            }
            if !workflows.is_empty() {
                register_files(&pool, &workflows).await.context("registering workflows")?;
            }
            let cfg = load_config(cfg_path)?;
            serve(listen, pool, cfg, with_worker, insecure_dev_login).await?;
        }
        Command::Worker { name } => {
            let cfg = load_config(cfg_path)?;
            let name = name.unwrap_or_else(|| format!("{}-{}", hostname(), std::process::id()));
            let shutdown = CancellationToken::new();
            let s2 = shutdown.clone();
            tokio::spawn(async move {
                shutdown_signal().await;
                s2.cancel();
            });
            Worker::new(pool, cfg, name).run(shutdown).await?;
        }
        Command::Trigger { workflow, input } => {
            let input: Value = serde_json::from_str(&input).context("--input must be JSON")?;
            let out = foreman_engine::trigger(&pool, &workflow, input, TriggerOpts { by: "cli".into(), ..Default::default() }).await?;
            println!("{}", serde_json::to_string_pretty(&out)?);
        }
        Command::Runs { run: Some(id), .. } => {
            let run = foreman_store::get_run(&pool, id).await?.context("no such run")?;
            println!("{} {} v{} {} (by {})", run.id, run.workflow, run.version, run.status, run.triggered_by);
            for s in foreman_store::steps(&pool, id).await? {
                println!("  {:<20} {:<10} attempt {} {}", s.step_id, s.status, s.attempt, s.error.map(|e| e.to_string()).unwrap_or_default());
            }
        }
        Command::Runs { run: None, workflow } => {
            for r in foreman_store::list_runs(&pool, workflow.as_deref(), None, 30).await? {
                println!("{} {:<24} {:<10} {}", r.id, r.workflow, r.status, r.created_at.format("%Y-%m-%d %H:%M:%S"));
            }
        }
        Command::Approvals => {
            for a in foreman_engine::open_approvals(&pool, None).await? {
                println!("{} {:<24} {:<16} {}", a.id, a.workflow, a.step_id, a.spec.get("title").and_then(Value::as_str).unwrap_or(""));
            }
        }
        Command::Approve { id, action, note } => {
            let out = foreman_engine::resolve_approval(&pool, id, json!({ "action": action, "note": note }), "cli").await?;
            println!("{}", serde_json::to_string_pretty(&out)?);
        }
        Command::Token { action } => match action {
            TokenCmd::Create { name, scopes, expires_in } => {
                let expires = expires_in
                    .map(|d| humantime::parse_duration(&d).map(|d| chrono::Utc::now() + chrono::Duration::from_std(d).unwrap_or_default()))
                    .transpose()?;
                let (id, secret) = foreman_store::create_token(&pool, &name, &scopes, "cli", expires).await?;
                foreman_store::audit(&pool, "cli", "token.create", Some(&id.to_string()), json!({ "name": name, "scopes": scopes })).await?;
                eprintln!("token {id} created; the secret is shown once:");
                println!("{secret}");
            }
            TokenCmd::List => {
                for t in foreman_store::list_tokens(&pool).await? {
                    let state = if t.revoked_at.is_some() { "revoked" } else { "active" };
                    println!("{} {:<24} {:<8} {}", t.id, t.name, state, t.scopes.join(" "));
                }
            }
            TokenCmd::Revoke { id } => {
                if !foreman_store::revoke_token(&pool, id).await? {
                    bail!("no active token {id}");
                }
                foreman_store::audit(&pool, "cli", "token.revoke", Some(&id.to_string()), json!({})).await?;
                eprintln!("revoked");
            }
        },
        Command::Validate { .. } | Command::Schema => unreachable!(),
    }
    Ok(ExitCode::SUCCESS)
}

fn hostname() -> String {
    std::fs::read_to_string("/proc/sys/kernel/hostname").map(|s| s.trim().to_owned()).unwrap_or_else(|_| "worker".into())
}

async fn serve(listen: SocketAddr, pool: PgPool, cfg: Config, with_worker: bool, dev_login: bool) -> Result<()> {
    if dev_login {
        tracing::warn!("INSECURE: --insecure-dev-login makes every browser request an admin");
    }
    let engine_cfg = engine_config(&cfg)?;
    let app = app::App::new(pool.clone(), cfg.clone(), engine_cfg.clone(), dev_login);

    let router = foreman::router(&app);

    let shutdown = CancellationToken::new();
    let (engine_stop, engine_rx) = tokio::sync::watch::channel(false);
    let engine = tokio::spawn(foreman_engine::run_engine(pool.clone(), engine_cfg, engine_rx));
    let worker = with_worker.then(|| {
        let w = Worker::new(pool.clone(), cfg, format!("{}-serve", hostname()));
        tokio::spawn(w.run(shutdown.clone()))
    });

    let listener = tokio::net::TcpListener::bind(listen).await.with_context(|| format!("binding {listen}"))?;
    tracing::info!(%listen, "foreman serving");
    let s2 = shutdown.clone();
    axum::serve(listener, router)
        .with_graceful_shutdown(async move {
            shutdown_signal().await;
            s2.cancel();
        })
        .await?;
    shutdown.cancel();
    let _ = engine_stop.send(true);
    let _ = engine.await;
    if let Some(w) = worker {
        let _ = w.await;
    }
    Ok(())
}

async fn shutdown_signal() {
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
