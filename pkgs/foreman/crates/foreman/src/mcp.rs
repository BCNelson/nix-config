//! MCP over streamable HTTP.
//!
//! * `/mcp` — for external agents (Claude Code, Codex, …) with a foreman API
//!   token: list/validate/register/trigger workflows, inspect and wait for
//!   runs, emit events. Every tool checks the caller's scopes.
//! * `/agent-mcp/<run_id>` — the gateway an agent *inside* a run talks to,
//!   with the short-lived `run:<id>:agent` token the worker minted: report
//!   progress into the run log, emit events, read/write the workflow's KV,
//!   read the run's context.
//!
//! Approvals are deliberately absent: they are human-only.

use std::sync::Arc;
use std::time::Duration;

use axum::Router;
use axum::extract::{Request, State};
use axum::http::StatusCode;
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use foreman_core::Workflow;
use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{CallToolResult, ServerCapabilities, ServerConfig};
use rmcp::service::RequestContext;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::streamable_http_server::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler, schemars, tool, tool_handler, tool_router};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::app::App;
use crate::auth::Principal;

fn principal(ctx: &RequestContext<RoleServer>) -> Result<Principal, ErrorData> {
    ctx.extensions
        .get::<axum::http::request::Parts>()
        .and_then(|p| p.extensions.get::<Principal>().cloned())
        .ok_or_else(|| ErrorData::invalid_request("unauthenticated", None))
}

fn need(p: &Principal, scope: &str) -> Result<(), ErrorData> {
    if p.allows(scope) { Ok(()) } else { Err(ErrorData::invalid_request(format!("missing scope `{scope}`"), None)) }
}

fn ok(v: Value) -> Result<CallToolResult, ErrorData> {
    Ok(CallToolResult::structured(v))
}

fn fail(e: impl std::fmt::Display) -> ErrorData {
    ErrorData::internal_error(e.to_string(), None)
}

#[derive(Clone)]
pub struct ForemanMcp {
    app: App,
    #[allow(dead_code)] // read by #[tool_handler]
    tool_router: ToolRouter<Self>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct NameParam {
    /// Workflow name.
    pub name: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct YamlParam {
    /// The workflow definition as YAML (see the workflow_schema tool).
    pub yaml: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct TriggerParam {
    pub name: String,
    /// Run input (a JSON object).
    #[serde(default)]
    pub input: Option<Value>,
    /// A repeat trigger with the same key returns the first run.
    #[serde(default)]
    pub dedup_key: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct RunParam {
    pub run_id: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct WaitParam {
    pub run_id: String,
    /// Seconds to block (max 300). Returns `pending: true` if still running.
    #[serde(default)]
    pub timeout_sec: Option<u64>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct LogParam {
    pub run_id: String,
    /// Return lines after this log id (from a previous call).
    #[serde(default)]
    pub after: Option<i64>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ListRunsParam {
    #[serde(default)]
    pub workflow: Option<String>,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default)]
    pub limit: Option<i64>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct EventParam {
    pub key: String,
    #[serde(default)]
    pub payload: Option<Value>,
}

fn run_id(s: &str) -> Result<Uuid, ErrorData> {
    s.parse().map_err(|_| ErrorData::invalid_params("run_id is not a UUID", None))
}

#[tool_router]
impl ForemanMcp {
    pub fn new(app: App) -> Self {
        Self { app, tool_router: Self::tool_router() }
    }

    #[tool(description = "List registered workflows (latest version of each).")]
    async fn list_workflows(&self, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        let all = foreman_store::latest_workflows(&self.app.pool).await.map_err(fail)?;
        let v: Vec<Value> = all
            .into_iter()
            .filter(|w| p.allows(&format!("workflow:{}:read", w.name)) || p.allows(&format!("workflow:{}:trigger", w.name)))
            .map(|w| json!({ "name": w.name, "version": w.version, "description": w.spec.get("description"), "triggers": w.spec.get("triggers"), "inputs": w.spec.get("inputs") }))
            .collect();
        ok(json!({ "workflows": v }))
    }

    #[tool(description = "Get a workflow's full definition.")]
    async fn get_workflow(&self, Parameters(q): Parameters<NameParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        need(&p, &format!("workflow:{}:read", q.name))?;
        let w = foreman_store::latest_workflow(&self.app.pool, &q.name).await.map_err(fail)?.ok_or_else(|| ErrorData::invalid_params("no such workflow", None))?;
        ok(json!({ "name": w.name, "version": w.version, "spec": w.spec }))
    }

    #[tool(description = "The JSON Schema of the workflow YAML format.")]
    async fn workflow_schema(&self) -> Result<CallToolResult, ErrorData> {
        ok(json!({ "schema": Workflow::json_schema(), "local_kinds": foreman_engine::LOCAL_KINDS, "worker_kinds": foreman_worker::WORKER_KINDS }))
    }

    #[tool(description = "Validate a workflow YAML without registering it. Returns every problem found.")]
    async fn validate_workflow(&self, Parameters(q): Parameters<YamlParam>) -> Result<CallToolResult, ErrorData> {
        match Workflow::from_yaml(&q.yaml) {
            Ok(wf) => match crate::api::check_kinds(&wf) {
                Ok(()) => ok(json!({ "valid": true, "name": wf.name, "steps": wf.all_steps().count() })),
                Err(e) => ok(json!({ "valid": false, "errors": e })),
            },
            Err(e) => ok(json!({ "valid": false, "errors": e.to_string() })),
        }
    }

    #[tool(description = "Register (or update) a workflow from YAML. Needs workflow:<name>:register.")]
    async fn register_workflow(&self, Parameters(q): Parameters<YamlParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        let name = Workflow::from_yaml(&q.yaml).map(|w| w.name).map_err(|e| ErrorData::invalid_params(e.to_string(), None))?;
        need(&p, &format!("workflow:{name}:register"))?;
        let r = crate::api::register_yaml(&self.app, &q.yaml, &format!("mcp:{}", p.label()), &p.label())
            .await
            .map_err(|e| ErrorData::invalid_params(format!("{:?}", e.into_response().status()), None))?;
        ok(r)
    }

    #[tool(description = "Start a workflow run. Returns the outcome (started, deduplicated, signalled, debounced, skipped) and the run id.")]
    async fn trigger_workflow(&self, Parameters(q): Parameters<TriggerParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        need(&p, &format!("workflow:{}:trigger", q.name))?;
        let opts = foreman_engine::TriggerOpts { by: p.label(), dedup_key: q.dedup_key, ..Default::default() };
        let out = foreman_engine::trigger(&self.app.pool, &q.name, q.input.unwrap_or_else(|| json!({})), opts)
            .await
            .map_err(|e| ErrorData::invalid_params(e.to_string(), None))?;
        let mut v = serde_json::to_value(&out).map_err(fail)?;
        if let Some(id) = out.run_id() {
            v["url"] = json!(format!("{}/runs/{id}", self.app.base_url));
        }
        ok(v)
    }

    #[tool(description = "List recent runs, optionally filtered by workflow and status.")]
    async fn list_runs(&self, Parameters(q): Parameters<ListRunsParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        let runs = foreman_store::list_runs(&self.app.pool, q.workflow.as_deref(), q.status.as_deref(), q.limit.unwrap_or(20).clamp(1, 200)).await.map_err(fail)?;
        let v: Vec<Value> = runs
            .into_iter()
            .filter(|r| p.allows(&format!("run:{}:read", r.workflow)))
            .map(|r| json!({ "id": r.id, "workflow": r.workflow, "status": r.status, "created_at": r.created_at, "triggered_by": r.triggered_by }))
            .collect();
        ok(json!({ "runs": v }))
    }

    #[tool(description = "Get a run with its steps (status, outputs, errors).")]
    async fn get_run(&self, Parameters(q): Parameters<RunParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        let v = crate::api::run_with_steps(&self.app, &p, run_id(&q.run_id)?).await.map_err(|_| ErrorData::invalid_params("no such run (or no access)", None))?;
        ok(v)
    }

    #[tool(description = "Block until a run finishes (or timeout_sec passes, max 300). Call again while `pending` is true.")]
    async fn wait_run(&self, Parameters(q): Parameters<WaitParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        let id = run_id(&q.run_id)?;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(q.timeout_sec.unwrap_or(120).min(300));
        loop {
            let v = crate::api::run_with_steps(&self.app, &p, id).await.map_err(|_| ErrorData::invalid_params("no such run (or no access)", None))?;
            let st = v["status"].as_str().unwrap_or_default().to_owned();
            let done = matches!(st.as_str(), "succeeded" | "failed" | "cancelled");
            if done || tokio::time::Instant::now() >= deadline {
                return ok(json!({ "pending": !done, "status": st, "run": v }));
            }
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
    }

    #[tool(description = "Read a run's log lines (after a given log id).")]
    async fn run_log(&self, Parameters(q): Parameters<LogParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        let id = run_id(&q.run_id)?;
        crate::api::run_with_steps(&self.app, &p, id).await.map_err(|_| ErrorData::invalid_params("no such run (or no access)", None))?;
        let lines = foreman_store::read_log(&self.app.pool, id, q.after.unwrap_or(0), 500).await.map_err(fail)?;
        let last = lines.last().map(|l| l.id);
        ok(json!({ "lines": lines, "next_after": last }))
    }

    #[tool(description = "Cancel a run. Needs run:<workflow>:cancel.")]
    async fn cancel_run(&self, Parameters(q): Parameters<RunParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        let id = run_id(&q.run_id)?;
        let run = foreman_store::get_run(&self.app.pool, id).await.map_err(fail)?.ok_or_else(|| ErrorData::invalid_params("no such run", None))?;
        need(&p, &format!("run:{}:cancel", run.workflow))?;
        let done = foreman_engine::cancel_run(&self.app.pool, id, &p.label()).await.map_err(fail)?;
        ok(json!({ "cancelled": done }))
    }

    #[tool(description = "Emit an event (wakes wait.event steps and event-triggered workflows). Needs event:<key>:emit.")]
    async fn emit_event(&self, Parameters(q): Parameters<EventParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let p = principal(&ctx)?;
        need(&p, &format!("event:{}:emit", q.key))?;
        let n = foreman_engine::emit_event(&self.app.pool, &q.key, q.payload.unwrap_or_else(|| json!({})), &p.label()).await.map_err(fail)?;
        ok(json!({ "resolved_waits": n }))
    }
}

#[tool_handler]
impl ServerHandler for ForemanMcp {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build()).with_instructions(
            "foreman runs workflows (DAGs of shell, LLM, agent, git/forge and wait steps). Use workflow_schema before writing a \
             workflow, validate_workflow before register_workflow, and wait_run with the returned run id to follow a run \
             (call it again while pending is true). Approvals are human-only and cannot be resolved here.",
        )
    }
}

/// Tools for an agent inside a run.
#[derive(Clone)]
pub struct RunGateway {
    app: App,
    #[allow(dead_code)] // read by #[tool_handler]
    tool_router: ToolRouter<Self>,
}

#[derive(Clone, Copy)]
pub struct GatewayRun(pub Uuid);

fn gateway_run(ctx: &RequestContext<RoleServer>) -> Result<Uuid, ErrorData> {
    ctx.extensions
        .get::<axum::http::request::Parts>()
        .and_then(|p| p.extensions.get::<GatewayRun>().copied())
        .map(|r| r.0)
        .ok_or_else(|| ErrorData::invalid_request("no run", None))
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ProgressParam {
    /// One line for the run log (shown live in the UI).
    pub message: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct KvGet {
    pub key: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct KvSet {
    pub key: String,
    pub value: Value,
}

#[tool_router]
impl RunGateway {
    pub fn new(app: App) -> Self {
        Self { app, tool_router: Self::tool_router() }
    }

    #[tool(description = "Report progress: one line into this run's live log.")]
    async fn report_progress(&self, Parameters(q): Parameters<ProgressParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let id = gateway_run(&ctx)?;
        foreman_store::append_log(&self.app.pool, id, None, "progress", &[q.message]).await.map_err(fail)?;
        ok(json!({ "ok": true }))
    }

    #[tool(description = "This run's input, step statuses and outputs so far.")]
    async fn get_run_context(&self, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let id = gateway_run(&ctx)?;
        let run = foreman_store::get_run(&self.app.pool, id).await.map_err(fail)?.ok_or_else(|| ErrorData::invalid_params("no such run", None))?;
        let steps = foreman_store::steps(&self.app.pool, id).await.map_err(fail)?;
        ok(json!({ "workflow": run.workflow, "input": run.input, "steps": steps, "feedback": run.context.get("feedback") }))
    }

    #[tool(description = "Emit an event (e.g. to wake another workflow waiting on it).")]
    async fn emit_event(&self, Parameters(q): Parameters<EventParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let id = gateway_run(&ctx)?;
        let n = foreman_engine::emit_event(&self.app.pool, &q.key, q.payload.unwrap_or_else(|| json!({})), &format!("run:{id}"))
            .await
            .map_err(fail)?;
        ok(json!({ "resolved_waits": n }))
    }

    #[tool(description = "Read a value from this workflow's durable key-value store.")]
    async fn kv_get(&self, Parameters(q): Parameters<KvGet>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let id = gateway_run(&ctx)?;
        let run = foreman_store::get_run(&self.app.pool, id).await.map_err(fail)?.ok_or_else(|| ErrorData::invalid_params("no such run", None))?;
        let v: Option<Value> = sqlx::query_scalar("SELECT value FROM kv WHERE namespace = $1 AND key = $2")
            .bind(&run.workflow)
            .bind(&q.key)
            .fetch_optional(&self.app.pool)
            .await
            .map_err(fail)?;
        ok(json!({ "found": v.is_some(), "value": v }))
    }

    #[tool(description = "Write a value to this workflow's durable key-value store.")]
    async fn kv_set(&self, Parameters(q): Parameters<KvSet>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let id = gateway_run(&ctx)?;
        let run = foreman_store::get_run(&self.app.pool, id).await.map_err(fail)?.ok_or_else(|| ErrorData::invalid_params("no such run", None))?;
        sqlx::query("INSERT INTO kv (namespace, key, value) VALUES ($1, $2, $3) ON CONFLICT (namespace, key) DO UPDATE SET value = EXCLUDED.value, updated_at = now()")
            .bind(&run.workflow)
            .bind(&q.key)
            .bind(&q.value)
            .execute(&self.app.pool)
            .await
            .map_err(fail)?;
        ok(json!({ "ok": true }))
    }
}

#[tool_handler]
impl ServerHandler for RunGateway {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
            .with_instructions("Tools for the foreman run you are working in: report progress, read the run context, emit events, durable KV.")
    }
}

fn config(app: &App) -> StreamableHttpServerConfig {
    // Accept the public host as well as loopback (nginx forwards Host).
    let mut hosts = vec!["localhost".to_owned(), "127.0.0.1".to_owned(), "::1".to_owned()];
    if let Ok(u) = reqwest::Url::parse(&app.base_url)
        && let Some(h) = u.host_str()
    {
        hosts.push(h.to_owned());
        if let Some(port) = u.port() {
            hosts.push(format!("{h}:{port}"));
        }
    }
    StreamableHttpServerConfig::default().with_allowed_hosts(hosts)
}

async fn require_principal(State(app): State<App>, mut req: Request, next: Next) -> Response {
    let (mut parts, body) = req.into_parts();
    match crate::auth::resolve(&app, &parts).await {
        Ok(Some(p)) => {
            parts.extensions.insert(p);
            req = Request::from_parts(parts, body);
            next.run(req).await
        }
        _ => (StatusCode::UNAUTHORIZED, "foreman MCP needs a bearer token").into_response(),
    }
}

/// `/agent-mcp/<id>`: the token must carry `run:<id>:agent`.
async fn require_run_token(State(app): State<App>, req: Request, next: Next) -> Response {
    let (mut parts, body) = req.into_parts();
    let path = parts.extensions.get::<axum::extract::OriginalUri>().map_or_else(|| parts.uri.path().to_owned(), |u| u.path().to_owned());
    let id = path.trim_start_matches("/agent-mcp/").split('/').next().and_then(|s| s.parse::<Uuid>().ok());
    let Some(id) = id else { return (StatusCode::NOT_FOUND, "no run id").into_response() };
    match crate::auth::resolve(&app, &parts).await {
        Ok(Some(p)) if p.allows(&format!("run:{id}:agent")) => {
            parts.extensions.insert(p);
            parts.extensions.insert(GatewayRun(id));
            next.run(Request::from_parts(parts, body)).await
        }
        _ => (StatusCode::UNAUTHORIZED, "this run's gateway needs its run token").into_response(),
    }
}

pub fn router(app: &App) -> Router<App> {
    let external = {
        let app2 = app.clone();
        StreamableHttpService::new(move || Ok(ForemanMcp::new(app2.clone())), Arc::new(LocalSessionManager::default()), config(app))
    };
    let gateway = {
        let app2 = app.clone();
        StreamableHttpService::new(move || Ok(RunGateway::new(app2.clone())), Arc::new(LocalSessionManager::default()), config(app))
    };
    Router::new()
        .nest_service("/mcp", Router::new().fallback_service(external).layer(axum::middleware::from_fn_with_state(app.clone(), require_principal)))
        .nest_service("/agent-mcp", Router::new().fallback_service(gateway).layer(axum::middleware::from_fn_with_state(app.clone(), require_run_token)))
}
