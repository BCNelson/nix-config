//! Test harness: a fresh database per test (cloned from
//! FOREMAN_TEST_DATABASE_URL's server), the real engine loop and a real
//! worker, all in-process.
#![allow(dead_code)]

use std::path::{Path, PathBuf};
use std::time::Duration;

use foreman_core::Workflow;
use foreman_engine::{EngineConfig, TriggerOpts, TriggerOutcome};
use foreman_store::sqlx::{self, PgPool};
use foreman_worker::{Config, Worker};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

pub struct Harness {
    pub pool: PgPool,
    pub dir: tempfile::TempDir,
    pub bin: PathBuf,
    shutdown: CancellationToken,
    worker: Option<Worker>,
    engine_stop: tokio::sync::watch::Sender<bool>,
    admin_url: String,
    db: String,
}

pub fn db_url() -> Option<String> {
    std::env::var("FOREMAN_TEST_DATABASE_URL").ok()
}

/// Replace the dbname in a `postgres:///name?...` URL.
fn with_db(url: &str, db: &str) -> String {
    let (head, query) = url.split_once('?').map_or((url, None), |(h, q)| (h, Some(q)));
    let base = head.rsplit_once('/').map_or(head, |(b, _)| b);
    match query {
        Some(q) => format!("{base}/{db}?{q}"),
        None => format!("{base}/{db}"),
    }
}

impl Harness {
    /// None when no test database is configured (the test is skipped).
    pub async fn new(config: impl FnOnce(&Path, &mut Config)) -> Option<Self> {
        let mut h = Self::without_worker(config).await?;
        h.start_worker();
        Some(h)
    }

    pub fn start_worker(&mut self) {
        if let Some(w) = self.worker.take() {
            tokio::spawn(w.run(self.shutdown.clone()));
        }
    }

    pub async fn without_worker(config: impl FnOnce(&Path, &mut Config)) -> Option<Self> {
        let admin_url = db_url()?;
        let admin = foreman_store::connect(&admin_url, 1).await.expect("connect admin");
        let db = format!("t_{}", Uuid::new_v4().simple());
        sqlx::query(sqlx::AssertSqlSafe(format!("CREATE DATABASE {db}"))).execute(&admin).await.expect("create db");
        let pool = foreman_store::connect(&with_db(&admin_url, &db), 20).await.expect("connect test db");
        foreman_store::migrate(&pool).await.expect("migrate");

        let dir = tempfile::tempdir().expect("tempdir");
        let bin = dir.path().join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let mut cfg = Config::default();
        cfg.worker.workspaces_dir = dir.path().join("ws");
        cfg.worker.slots = 4;
        cfg.environments.insert(
            "local".into(),
            serde_json::from_value(json!({ "backend": "local", "path": [bin.display().to_string()] })).unwrap(),
        );
        config(dir.path(), &mut cfg);

        let shutdown = CancellationToken::new();
        let worker = Worker::new(pool.clone(), cfg, "test-worker".into());
        let (engine_stop, rx) = tokio::sync::watch::channel(false);
        let ecfg = EngineConfig { base_url: "http://foreman.test".into(), forge_poll: Duration::from_millis(200), ..Default::default() };
        tokio::spawn(foreman_engine::run_engine(pool.clone(), ecfg, rx));
        Some(Self { pool, dir, bin, shutdown, worker: Some(worker), engine_stop, admin_url, db })
    }

    pub async fn register(&self, yaml: &str) -> Workflow {
        let wf = Workflow::from_yaml(yaml).unwrap_or_else(|e| panic!("{e}"));
        foreman_store::register_workflow(&self.pool, &wf, "test").await.unwrap();
        sqlx::query("SELECT pg_notify('foreman_workflows', $1)").bind(&wf.name).execute(&self.pool).await.unwrap();
        wf
    }

    pub async fn trigger(&self, name: &str, input: Value) -> TriggerOutcome {
        foreman_engine::trigger(&self.pool, name, input, TriggerOpts { by: "test".into(), ..Default::default() }).await.unwrap()
    }

    pub async fn start(&self, name: &str, input: Value) -> Uuid {
        match self.trigger(name, input).await {
            TriggerOutcome::Started { run_id } => run_id,
            other => panic!("expected a started run, got {other:?}"),
        }
    }

    pub async fn status(&self, run: Uuid) -> String {
        sqlx::query_scalar("SELECT status::text FROM runs WHERE id = $1").bind(run).fetch_one(&self.pool).await.unwrap()
    }

    /// Wait until the run reaches a terminal status (or `want`).
    pub async fn wait_status(&self, run: Uuid, want: &[&str], secs: u64) -> String {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
        loop {
            let s = self.status(run).await;
            if want.contains(&s.as_str()) {
                return s;
            }
            if tokio::time::Instant::now() > deadline {
                let steps = self.steps(run).await;
                let log = self.log(run).await;
                panic!("run {run} stuck in {s} (wanted {want:?})\nsteps: {steps:#}\nlog:\n{log}");
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    pub async fn finish(&self, run: Uuid) -> String {
        self.wait_status(run, &["succeeded", "failed", "cancelled"], 30).await
    }

    pub async fn steps(&self, run: Uuid) -> Value {
        let rows = foreman_store::steps(&self.pool, run).await.unwrap();
        Value::Object(rows.into_iter().map(|s| (s.step_id.clone(), serde_json::to_value(&s).unwrap())).collect())
    }

    pub async fn step(&self, run: Uuid, id: &str) -> Value {
        self.steps(run).await[id].clone()
    }

    pub async fn log(&self, run: Uuid) -> String {
        foreman_store::read_log(&self.pool, run, 0, 10_000)
            .await
            .unwrap()
            .into_iter()
            .map(|l| format!("[{}:{}] {}", l.step_id.unwrap_or_default(), l.stream, l.line))
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// Write an executable script into the harness bin dir (on PATH for the
    /// `local` environment).
    pub fn script(&self, name: &str, body: &str) -> PathBuf {
        let p = self.bin.join(name);
        // An absolute interpreter: the Nix build sandbox has no /usr/bin/env.
        let bash = std::env::var_os("PATH")
            .and_then(|path| std::env::split_paths(&path).map(|d| d.join("bash")).find(|b| b.is_file()))
            .expect("bash on PATH");
        std::fs::write(&p, format!("#!{}\nset -euo pipefail\n{body}\n", bash.display())).unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    }

    pub async fn shutdown(self) {
        self.shutdown.cancel();
        let _ = self.engine_stop.send(true);
        tokio::time::sleep(Duration::from_millis(300)).await;
        self.pool.close().await;
        if let Ok(admin) = foreman_store::connect(&self.admin_url, 1).await {
            let _ = sqlx::query(sqlx::AssertSqlSafe(format!("DROP DATABASE IF EXISTS {} WITH (FORCE)", self.db))).execute(&admin).await;
        }
    }
}

#[macro_export]
macro_rules! harness {
    () => {
        $crate::harness!(|_, _| {})
    };
    ($cfg:expr) => {
        match common::Harness::new($cfg).await {
            Some(h) => h,
            None => {
                eprintln!("FOREMAN_TEST_DATABASE_URL not set; skipping");
                return;
            }
        }
    };
}
