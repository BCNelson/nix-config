//! Code-first workflows for foreman (the Hatchet-style front-end).
//!
//! An SDK worker is a Rust binary that registers workflows (built with
//! [`Workflow::builder`]) and implements step kinds named
//! `sdk:<worker>/<fn>`. The engine routes those steps to it by tag; YAML
//! workflows can use them too. Step bodies get a [`StepCtx`] with durable
//! helpers:
//!
//! * `ctx.checkpoint(name, || async { ... })` — memoized across re-runs;
//! * `ctx.sleep(d)`, `ctx.wait_for_event(key, filter, timeout)`,
//!   `ctx.wait_run(id)` — suspend the step (freeing its slot) and re-run it
//!   from the top later; completed checkpoints return their stored values;
//! * `ctx.spawn(workflow, input)` — start a child run exactly once.
//!
//! There is no determinism rule: code between checkpoints simply re-runs.
//!
//! ```no_run
//! # async fn demo(pool: sqlx::PgPool) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
//! use foreman_sdk::{Sdk, Workflow, json};
//! let sdk = Sdk::new("billing");
//! let wf = Workflow::builder("invoice")
//!     .step("total", &sdk.kind("total")).with("customer", "{{ input.customer }}").done()
//!     .build()?;
//! sdk.workflow(wf)
//!     .step("total", |ctx, input| async move {
//!         let n: u64 = ctx.checkpoint("lookup", || async { Ok(42) }).await?;
//!         Ok(json!({ "customer": input["customer"], "total": n }))
//!     })
//!     .run(pool, Default::default(), Default::default())
//!     .await?;
//! # Ok(()) }
//! ```

use std::collections::HashMap;
use std::future::Future;
use std::sync::Arc;

use futures::FutureExt;
pub use foreman_core::{Workflow, WorkflowBuilder, StepBuilder};
pub use foreman_worker::{Config, StepCtx, StepError};
pub use serde_json::{Value, json};
use sqlx::PgPool;
use tokio_util::sync::CancellationToken;

pub struct Sdk {
    name: String,
    workflows: Vec<Workflow>,
    steps: HashMap<String, foreman_worker::Handler>,
}

impl Sdk {
    pub fn new(name: &str) -> Self {
        Self { name: name.to_owned(), workflows: vec![], steps: HashMap::new() }
    }

    /// The step kind for one of this worker's functions: `sdk:<worker>/<fn>`.
    pub fn kind(&self, func: &str) -> String {
        format!("sdk:{}/{func}", self.name)
    }

    pub fn workflow(mut self, wf: Workflow) -> Self {
        self.workflows.push(wf);
        self
    }

    pub fn step<F, Fut>(mut self, func: &str, f: F) -> Self
    where
        F: Fn(StepCtx, Value) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<Value, StepError>> + Send + 'static,
    {
        let f = Arc::new(f);
        let h: foreman_worker::Handler = Arc::new(move |ctx, input| {
            let f = f.clone();
            async move { f(ctx, input).await }.boxed()
        });
        let kind = self.kind(func);
        self.steps.insert(kind, h);
        self
    }

    /// A step with typed input/output.
    pub fn typed_step<I, O, F, Fut>(self, func: &str, f: F) -> Self
    where
        I: serde::de::DeserializeOwned + Send + 'static,
        O: serde::Serialize + Send + 'static,
        F: Fn(StepCtx, I) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<O, StepError>> + Send + 'static,
    {
        let f = Arc::new(f);
        self.step(func, move |ctx, input| {
            let f = f.clone();
            async move {
                let i: I = serde_json::from_value(input).map_err(|e| StepError::fatal(format!("bad input: {e}")))?;
                let o = f(ctx, i).await?;
                serde_json::to_value(o).map_err(|e| StepError::fatal(e.to_string()))
            }
        })
    }

    /// Register the workflows (source `worker:<name>`) and run a worker that
    /// claims only this SDK's step kinds.
    pub async fn run(self, pool: PgPool, mut config: Config, shutdown: CancellationToken) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        for wf in &self.workflows {
            let reg = foreman_store::register_workflow(&pool, wf, &format!("worker:{}", self.name)).await?;
            tracing::info!(workflow = %wf.name, version = reg.version, "registered");
        }
        sqlx::query("SELECT pg_notify('foreman_workflows', $1)").bind(&self.name).execute(&pool).await?;
        config.worker.tags = vec![format!("sdk:{}", self.name)];
        let worker = foreman_worker::Worker::new(pool, config, format!("sdk-{}", self.name)).with_custom(self.steps);
        worker.run(shutdown).await?;
        Ok(())
    }
}
