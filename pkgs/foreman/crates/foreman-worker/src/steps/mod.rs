//! Step kinds executed by workers.

mod agent;
mod forge;
mod git;
mod http;
mod llm;
mod shell;

use serde_json::Value;

use crate::ctx::{StepCtx, StepError, StepResult};

/// Kinds a worker can run (the engine runs `foreman_engine::LOCAL_KINDS`).
pub const WORKER_KINDS: &[&str] = &[
    "shell.run",
    "http.request",
    "notify.ntfy",
    "llm.complete",
    "llm.extract",
    "llm.classify",
    "agent.run",
    "git.checkout",
    "git.commit_push",
    "forge.open_pr",
    "forge.merge_pr",
    "forge.comment",
    "forge.issue",
    "forge.issue_find",
    "forge.issue_list",
    "forge.pr_list",
    "nixcfg.wait",
];

pub async fn run(ctx: &StepCtx, kind: &str, input: Value) -> StepResult {
    match kind {
        "shell.run" => shell::run(ctx, input).await,
        "nixcfg.wait" => shell::nixcfg_wait(ctx, input).await,
        "http.request" => http::request(ctx, input).await,
        "notify.ntfy" => http::ntfy(ctx, input).await,
        "llm.complete" | "llm.extract" | "llm.classify" => llm::run(ctx, kind, input).await,
        "agent.run" => agent::run(ctx, input).await,
        "git.checkout" => git::checkout(ctx, input).await,
        "git.commit_push" => git::commit_push(ctx, input).await,
        "forge.open_pr" => forge::open_pr(ctx, input).await,
        "forge.merge_pr" => forge::merge_pr(ctx, input).await,
        "forge.comment" => forge::comment(ctx, input).await,
        "forge.issue" => forge::issue(ctx, input).await,
        "forge.issue_find" => forge::issue_find(ctx, input).await,
        "forge.issue_list" => forge::issue_list(ctx, input).await,
        "forge.pr_list" => forge::pr_list(ctx, input).await,
        other => Err(StepError::fatal(format!("this worker cannot run step kind `{other}`"))),
    }
}
