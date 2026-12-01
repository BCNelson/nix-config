//! Foreman's workflow IR.
//!
//! Both front-ends -- YAML files and (from M1) the Rust SDK -- produce a
//! [`Workflow`]; the engine only ever sees this type. Keeping it the single
//! source of truth is what makes "two front-ends" cost a parser rather than a
//! second engine (see DESIGN.md, "Workflow definition").
//!
//! M0 scope: the shape of a workflow, parsing, and *static* validation (ids,
//! `needs` references, cycles, durations, limits). Kind-specific `with:`
//! validation arrives with the `StepKind` registry in M1, and CEL/minijinja
//! syntax checks with the expression layer.

mod builder;
pub mod expr;
pub mod schedule;
mod validate;

use std::collections::BTreeMap;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

pub use builder::{StepBuilder, WorkflowBuilder};
pub use validate::{ValidationError, validate};

/// A workflow definition: a DAG of steps plus triggers and flow control.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Workflow {
    /// Unique name; `[a-z0-9][a-z0-9_-]*`. Runs and API tokens refer to it
    /// (`workflow:<name>:trigger`).
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub triggers: Vec<Trigger>,
    /// Limits how many runs of this workflow execute at once, per key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub concurrency: Option<Concurrency>,
    /// At most one live run per key; what a new trigger does otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub singleton: Option<Singleton>,
    /// Coalesce triggers with the same key that arrive within `window`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub debounce: Option<Debounce>,
    /// Default sandbox environment for steps that run in one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub environment: Option<String>,
    /// Named outbound credentials steps may use (human-managed in foreman).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub connections: Vec<String>,
    /// Declared input fields (JSON Schema), validated at trigger time.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inputs: Option<serde_json::Value>,
    pub steps: Vec<Step>,
    /// Steps run when the workflow fails (compensation, notification).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub on_failure: Vec<Step>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Trigger {
    /// Started from the UI, CLI or MCP by a principal with the trigger scope.
    Manual {},
    /// Cron expression (seconds optional), evaluated in `timezone` (UTC default).
    Cron {
        schedule: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        timezone: Option<String>,
    },
    /// Inbound HTTP: an API token scoped to this workflow, or an HMAC-signed
    /// forge webhook.
    Webhook {
        auth: WebhookAuth,
        /// CEL over the request payload; the run starts only if it is true.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        filter: Option<String>,
    },
    /// An event emitted inside foreman (or POSTed with `event:emit` scope).
    Event {
        key: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        filter: Option<String>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum WebhookAuth {
    Token,
    HmacForgejo,
    HmacGithub,
    /// `Authorization: Bearer <secret>` with a per-workflow shared secret, for
    /// senders that can't sign bodies (Alertmanager, Cadence).
    Bearer,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Concurrency {
    /// CEL expression over the run input; runs with equal keys share the limit.
    pub key: String,
    #[serde(default = "one")]
    pub max: u32,
    #[serde(default)]
    pub strategy: ConcurrencyStrategy,
}

fn one() -> u32 {
    1
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ConcurrencyStrategy {
    /// Wait for a free slot, FIFO within a key.
    #[default]
    Queue,
    /// Fair across keys (Hatchet's GROUP_ROUND_ROBIN).
    RoundRobin,
    /// Newest wins: cancel the running one.
    CancelInProgress,
    /// Oldest wins: drop the new one.
    CancelNewest,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Singleton {
    pub key: String,
    #[serde(default)]
    pub on_conflict: SingletonConflict,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum SingletonConflict {
    /// Drop the new trigger.
    #[default]
    Skip,
    /// Deliver the new trigger's payload to the live run as a signal.
    Signal,
    /// Cancel the live run and start the new one.
    CancelInProgress,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Debounce {
    pub key: String,
    /// e.g. `2m`.
    pub window: String,
}

/// One node of the DAG.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Step {
    /// Unique within the workflow (including `on_failure`); `[a-z0-9][a-z0-9_-]*`.
    pub id: String,
    /// Step kind, optionally versioned: `shell.run`, `agent.run@1`, `sdk:<worker>/<fn>`.
    pub kind: String,
    /// Steps that must finish (complete or be skipped) before this one is ready.
    ///
    /// Skips propagate like GitHub Actions `needs`: a step *without* `if` is
    /// skipped when any of its needs was skipped. A step *with* `if` is
    /// evaluated once every need is terminal, so it can join branches, e.g.
    /// `if: "steps.a.status == 'completed' || steps.b.status == 'completed'"`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub needs: Vec<String>,
    /// CEL over `{ input, steps, run }`; when false the step is skipped.
    #[serde(default, rename = "if", skip_serializing_if = "Option::is_none")]
    pub condition: Option<String>,
    /// Kind-specific arguments. String values are minijinja templates
    /// rendered against `{ input, steps, run }` at dispatch time.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub with: BTreeMap<String, serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry: Option<Retry>,
    /// Per-attempt timeout, e.g. `90m`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout: Option<String>,
    /// Worker tag to route to (Windmill-style trust zones). Defaults by kind.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tag: Option<String>,
    /// Re-enter an earlier step when this one fails (or when `when` holds):
    /// the target and everything downstream of it go back to pending, and
    /// this step's output/error is available to them as `feedback.<to>`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_back: Option<LoopBack>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct LoopBack {
    /// An ancestor of this step (through `needs`).
    pub to: String,
    #[serde(default = "three")]
    pub max_iters: u32,
    /// CEL over the usual context; default: this step failed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub when: Option<String>,
}

fn three() -> u32 {
    3
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Retry {
    pub max_attempts: u32,
    /// Initial backoff, e.g. `30s`; doubles per attempt up to `max_backoff`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backoff: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_backoff: Option<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum LoadError {
    #[error("parse error: {0}")]
    Parse(#[from] serde_saphyr::Error),
    #[error("invalid workflow:\n{}", .0.iter().map(|e| format!("  - {e}")).collect::<Vec<_>>().join("\n"))]
    Invalid(Vec<ValidationError>),
}

impl Workflow {
    /// Parse a YAML workflow and validate it.
    pub fn from_yaml(src: &str) -> Result<Self, LoadError> {
        let wf: Workflow = serde_saphyr::from_str(src)?;
        validate(&wf).map_err(LoadError::Invalid)?;
        Ok(wf)
    }

    /// JSON Schema of the YAML front-end (`foreman schema`), for editors and
    /// for agents writing workflows through MCP.
    pub fn json_schema() -> serde_json::Value {
        serde_json::to_value(schemars::schema_for!(Workflow)).expect("schema serializes")
    }

    /// Every step, main DAG first, then `on_failure`.
    pub fn all_steps(&self) -> impl Iterator<Item = &Step> {
        self.steps.iter().chain(self.on_failure.iter())
    }

    pub fn step(&self, id: &str) -> Option<&Step> {
        self.all_steps().find(|s| s.id == id)
    }

    /// `id` and every step that (transitively) needs it, within its section.
    pub fn descendants(&self, id: &str) -> Vec<String> {
        let section = if self.steps.iter().any(|s| s.id == id) { &self.steps } else { &self.on_failure };
        let mut out = vec![id.to_owned()];
        let mut i = 0;
        while i < out.len() {
            let cur = out[i].clone();
            for s in section {
                if s.needs.contains(&cur) && !out.contains(&s.id) {
                    out.push(s.id.clone());
                }
            }
            i += 1;
        }
        out
    }

    /// Cron schedules declared in `triggers`, with their index.
    pub fn crons(&self) -> impl Iterator<Item = (usize, &str, Option<&str>)> {
        self.triggers.iter().enumerate().filter_map(|(i, t)| match t {
            Trigger::Cron { schedule, timezone } => Some((i, schedule.as_str(), timezone.as_deref())),
            _ => None,
        })
    }
}
