//! The foreman engine.
//!
//! Postgres holds all state. The engine is a loop that drains "dirty" runs
//! and advances each one inside a transaction that holds the run row
//! (`FOR UPDATE SKIP LOCKED`), so any number of engine instances can run
//! side by side. Workers never touch steps: they write an outcome onto their
//! task row and mark the run dirty, and the engine applies it here. Retries,
//! loop-backs, skips, failure handling and completion therefore live in one
//! place.
//!
//! Step kinds the engine executes itself (no worker slot): `noop`,
//! `transform`, `wait.sleep`, `wait.approval`, `wait.event`, `event.emit`,
//! `workflow.spawn`, `kv.get`, `kv.set`. Everything else becomes a task.

mod advance;
mod forge_review;
mod notify;
mod tick;
mod trigger;
mod waits;

use std::time::Duration;

pub use advance::{LOCAL_KINDS, advance_run, build_context};
pub use notify::Notifier;
pub use tick::{run_engine, sync_schedules, tick_once};
pub use trigger::{TriggerOpts, TriggerOutcome, cancel_run, emit_event, trigger};
pub use waits::{ResolveError, open_approvals, resolve_approval};

#[derive(Debug, thiserror::Error)]
pub enum EngineError {
    #[error(transparent)]
    Store(#[from] foreman_store::StoreError),
    #[error(transparent)]
    Db(#[from] sqlx::Error),
    #[error("{0}")]
    Invalid(String),
    #[error("workflow `{0}` is not registered")]
    UnknownWorkflow(String),
}

pub type Result<T, E = EngineError> = std::result::Result<T, E>;

/// Engine-wide settings.
#[derive(Debug, Clone)]
pub struct EngineConfig {
    /// Public base URL, for links in notifications (`<base>/runs/<id>`).
    pub base_url: String,
    pub notifier: Notifier,
    /// Lease length for tasks; workers heartbeat at a third of it.
    pub lease: Duration,
    /// How long run logs are kept.
    pub log_retention: Duration,
    /// How often approvals with a `forge:` block re-read their PR's reviews.
    pub forge_poll: Duration,
}

impl Default for EngineConfig {
    fn default() -> Self {
        Self {
            base_url: "http://127.0.0.1:8470".into(),
            notifier: Notifier::default(),
            lease: Duration::from_secs(30),
            log_retention: Duration::from_secs(30 * 24 * 3600),
            forge_poll: Duration::from_secs(60),
        }
    }
}

pub(crate) fn parse_duration(s: &str) -> Result<Duration> {
    humantime::parse_duration(s).map_err(|e| EngineError::Invalid(format!("invalid duration `{s}`: {e}")))
}
