//! JSON API, webhooks and the run log stream.

use std::convert::Infallible;
use std::time::Duration;

use axum::body::Bytes;
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use foreman_core::Workflow;
use foreman_engine::TriggerOpts;
use hmac::{KeyInit, Mac};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::app::App;
use crate::auth::{AuthError, Principal, require, require_human};

pub fn router() -> Router<App> {
    Router::new()
        .route("/api/v1/version", get(|| async { Json(json!({ "name": "foreman", "version": env!("CARGO_PKG_VERSION") })) }))
        .route("/api/v1/whoami", get(whoami))
        .route("/api/v1/schema", get(|| async { Json(Workflow::json_schema()) }))
        .route("/api/v1/workflows", get(list_workflows).post(register_workflow))
        .route("/api/v1/workflows/{name}", get(get_workflow))
        .route("/api/v1/workflows/{name}/trigger", post(trigger))
        .route("/api/v1/runs", get(list_runs))
        .route("/api/v1/runs/{id}", get(get_run))
        .route("/api/v1/runs/{id}/log", get(run_log))
        .route("/api/v1/runs/{id}/stream", get(stream))
        .route("/api/v1/runs/{id}/cancel", post(cancel))
        .route("/api/v1/events/{key}", post(emit))
        .route("/api/v1/approvals", get(list_approvals))
        .route("/api/v1/approvals/{id}", post(resolve_approval))
        .route("/api/v1/tokens", get(list_tokens).post(create_token))
        .route("/api/v1/tokens/{id}", axum::routing::delete(revoke_token))
        .route("/hooks/{workflow}", post(webhook))
}

pub struct ApiError(StatusCode, String);

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({ "error": self.1 }))).into_response()
    }
}

impl From<AuthError> for ApiError {
    fn from(e: AuthError) -> Self {
        let r = e.into_response();
        Self(r.status(), "unauthorized".into())
    }
}

impl From<foreman_engine::EngineError> for ApiError {
    fn from(e: foreman_engine::EngineError) -> Self {
        match e {
            foreman_engine::EngineError::UnknownWorkflow(_) => Self(StatusCode::NOT_FOUND, e.to_string()),
            foreman_engine::EngineError::Invalid(_) => Self(StatusCode::UNPROCESSABLE_ENTITY, e.to_string()),
            _ => Self(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()),
        }
    }
}

impl From<foreman_store::StoreError> for ApiError {
    fn from(e: foreman_store::StoreError) -> Self {
        Self(StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
    }
}

impl From<sqlx::Error> for ApiError {
    fn from(e: sqlx::Error) -> Self {
        Self(StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
    }
}

type ApiResult<T = Json<Value>> = Result<T, ApiError>;

fn auth_err(e: AuthError) -> ApiError {
    match e {
        AuthError::Unauthenticated => ApiError(StatusCode::UNAUTHORIZED, "authentication required".into()),
        AuthError::Forbidden(s) => ApiError(StatusCode::FORBIDDEN, format!("missing scope `{s}`")),
        AuthError::HumanOnly => ApiError(StatusCode::FORBIDDEN, "this action needs a logged-in human".into()),
        AuthError::Internal(s) => ApiError(StatusCode::INTERNAL_SERVER_ERROR, s),
    }
}

async fn whoami(p: Principal) -> Json<Value> {
    Json(json!({ "principal": p.label(), "scopes": p.scopes(), "human": p.is_human() }))
}

/// Unknown step kinds are rejected at registration, not at run time.
pub fn check_kinds(wf: &Workflow) -> Result<(), String> {
    let mut bad = Vec::new();
    for s in wf.all_steps() {
        let k = s.kind.split_once('@').map_or(s.kind.as_str(), |(k, _)| k);
        if !(k.starts_with("sdk:") || foreman_engine::LOCAL_KINDS.contains(&k) || foreman_worker::WORKER_KINDS.contains(&k)) {
            bad.push(format!("steps[{}].kind: unknown step kind `{}`", s.id, s.kind));
        }
    }
    if bad.is_empty() { Ok(()) } else { Err(bad.join("\n")) }
}

pub async fn register_yaml(app: &App, yaml: &str, source: &str, by: &str) -> Result<Value, ApiError> {
    let wf = Workflow::from_yaml(yaml).map_err(|e| ApiError(StatusCode::UNPROCESSABLE_ENTITY, e.to_string()))?;
    check_kinds(&wf).map_err(|e| ApiError(StatusCode::UNPROCESSABLE_ENTITY, e))?;
    let reg = foreman_store::register_workflow(&app.pool, &wf, source).await?;
    sqlx::query("SELECT pg_notify('foreman_workflows', $1)").bind(&wf.name).execute(&app.pool).await?;
    foreman_store::audit(&app.pool, by, "workflow.register", Some(&wf.name), json!({ "version": reg.version, "created": reg.created })).await?;
    Ok(json!({ "name": wf.name, "version": reg.version, "created": reg.created }))
}

async fn register_workflow(State(app): State<App>, p: Principal, body: String) -> ApiResult {
    let name = Workflow::from_yaml(&body).map(|w| w.name).unwrap_or_default();
    require(&p, &format!("workflow:{name}:register")).map_err(auth_err)?;
    Ok(Json(register_yaml(&app, &body, &format!("api:{}", p.label()), &p.label()).await?))
}

async fn list_workflows(State(app): State<App>, p: Principal) -> ApiResult {
    let all = foreman_store::latest_workflows(&app.pool).await?;
    let visible: Vec<Value> = all
        .into_iter()
        .filter(|w| p.allows(&format!("workflow:{}:read", w.name)) || p.allows(&format!("workflow:{}:trigger", w.name)))
        .map(|w| json!({ "name": w.name, "version": w.version, "source": w.source, "created_at": w.created_at,
                          "description": w.spec.get("description") }))
        .collect();
    Ok(Json(Value::Array(visible)))
}

async fn get_workflow(State(app): State<App>, p: Principal, Path(name): Path<String>) -> ApiResult {
    require(&p, &format!("workflow:{name}:read")).map_err(auth_err)?;
    let w = foreman_store::latest_workflow(&app.pool, &name).await?.ok_or(ApiError(StatusCode::NOT_FOUND, "no such workflow".into()))?;
    Ok(Json(serde_json::to_value(w).unwrap_or_default()))
}

#[derive(Deserialize, Default)]
pub struct TriggerBody {
    #[serde(default)]
    input: Option<Value>,
    #[serde(default)]
    dedup_key: Option<String>,
}

async fn trigger(State(app): State<App>, p: Principal, Path(name): Path<String>, body: Bytes) -> ApiResult {
    require(&p, &format!("workflow:{name}:trigger")).map_err(auth_err)?;
    let tb: TriggerBody = if body.is_empty() {
        TriggerBody::default()
    } else {
        serde_json::from_slice(&body).map_err(|e| ApiError(StatusCode::BAD_REQUEST, format!("body must be JSON {{input, dedup_key}}: {e}")))?
    };
    let opts = TriggerOpts { by: p.label(), dedup_key: tb.dedup_key, ..Default::default() };
    let out = foreman_engine::trigger(&app.pool, &name, tb.input.unwrap_or_else(|| json!({})), opts).await?;
    let mut v = serde_json::to_value(&out).unwrap_or_default();
    if let Some(id) = out.run_id() {
        v["url"] = json!(format!("{}/runs/{id}", app.base_url));
    }
    Ok(Json(v))
}

#[derive(Deserialize)]
struct RunsQuery {
    workflow: Option<String>,
    status: Option<String>,
    limit: Option<i64>,
}

async fn list_runs(State(app): State<App>, p: Principal, Query(q): Query<RunsQuery>) -> ApiResult {
    let runs = foreman_store::list_runs(&app.pool, q.workflow.as_deref(), q.status.as_deref(), q.limit.unwrap_or(50).clamp(1, 500)).await?;
    let visible: Vec<Value> = runs
        .into_iter()
        .filter(|r| p.allows(&format!("run:{}:read", r.workflow)) || p.allows(&format!("run:{}:agent", r.id)))
        .map(|r| serde_json::to_value(r).unwrap_or_default())
        .collect();
    Ok(Json(Value::Array(visible)))
}

pub async fn run_with_steps(app: &App, p: &Principal, id: Uuid) -> Result<Value, ApiError> {
    let run = foreman_store::get_run(&app.pool, id).await?.ok_or(ApiError(StatusCode::NOT_FOUND, "no such run".into()))?;
    if !(p.allows(&format!("run:{}:read", run.workflow)) || p.allows(&format!("run:{id}:agent"))) {
        return Err(ApiError(StatusCode::FORBIDDEN, format!("missing scope `run:{}:read`", run.workflow)));
    }
    let steps = foreman_store::steps(&app.pool, id).await?;
    let mut v = serde_json::to_value(&run).unwrap_or_default();
    v["steps"] = serde_json::to_value(steps).unwrap_or_default();
    v["url"] = json!(format!("{}/runs/{id}", app.base_url));
    Ok(v)
}

async fn get_run(State(app): State<App>, p: Principal, Path(id): Path<Uuid>) -> ApiResult {
    Ok(Json(run_with_steps(&app, &p, id).await?))
}

#[derive(Deserialize)]
struct LogQuery {
    after: Option<i64>,
    limit: Option<i64>,
}

async fn run_log(State(app): State<App>, p: Principal, Path(id): Path<Uuid>, Query(q): Query<LogQuery>) -> ApiResult {
    run_with_steps(&app, &p, id).await?;
    let lines = foreman_store::read_log(&app.pool, id, q.after.unwrap_or(0), q.limit.unwrap_or(1000).clamp(1, 10_000)).await?;
    Ok(Json(serde_json::to_value(lines).unwrap_or_default()))
}

/// Server-sent events: log lines as they arrive, plus a `status` event when
/// the run's status changes; ends when the run is finished and drained.
async fn stream(State(app): State<App>, p: Principal, Path(id): Path<Uuid>, Query(q): Query<LogQuery>) -> Result<Response, ApiError> {
    run_with_steps(&app, &p, id).await?;
    let pool = app.pool.clone();
    let mut after = q.after.unwrap_or(0);
    let s = async_stream(move |tx: tokio::sync::mpsc::Sender<Result<Event, Infallible>>| async move {
        let mut last_status = String::new();
        let mut listener = sqlx::postgres::PgListener::connect_with(&pool).await.ok();
        if let Some(l) = listener.as_mut() {
            let _ = l.listen("foreman_log").await;
        }
        loop {
            let lines = foreman_store::read_log(&pool, id, after, 500).await.unwrap_or_default();
            for l in &lines {
                after = l.id;
                let ev = Event::default().event("log").id(l.id.to_string()).data(serde_json::to_string(l).unwrap_or_default());
                if tx.send(Ok(ev)).await.is_err() {
                    return;
                }
            }
            let status: Option<String> = sqlx::query_scalar("SELECT status::text FROM runs WHERE id = $1").bind(id).fetch_optional(&pool).await.ok().flatten();
            let status = status.unwrap_or_default();
            if status != last_status {
                last_status = status.clone();
                if tx.send(Ok(Event::default().event("status").data(&status))).await.is_err() {
                    return;
                }
            }
            if matches!(status.as_str(), "succeeded" | "failed" | "cancelled") && lines.is_empty() {
                let _ = tx.send(Ok(Event::default().event("end").data(&status))).await;
                return;
            }
            if lines.len() < 500 {
                match listener.as_mut() {
                    Some(l) => {
                        let _ = tokio::time::timeout(Duration::from_secs(2), l.recv()).await;
                    }
                    None => tokio::time::sleep(Duration::from_secs(1)).await,
                }
            }
        }
    });
    Ok(Sse::new(s).keep_alive(KeepAlive::default()).into_response())
}

/// A tiny mpsc-backed stream helper (avoids pulling in async-stream).
fn async_stream<F, Fut>(f: F) -> impl futures::Stream<Item = Result<Event, Infallible>>
where
    F: FnOnce(tokio::sync::mpsc::Sender<Result<Event, Infallible>>) -> Fut,
    Fut: std::future::Future<Output = ()> + Send + 'static,
{
    let (tx, rx) = tokio::sync::mpsc::channel(64);
    tokio::spawn(f(tx));
    tokio_stream_from(rx)
}

fn tokio_stream_from<T: Send + 'static>(mut rx: tokio::sync::mpsc::Receiver<T>) -> impl futures::Stream<Item = T> {
    futures::stream::poll_fn(move |cx| rx.poll_recv(cx))
}

async fn cancel(State(app): State<App>, p: Principal, Path(id): Path<Uuid>) -> ApiResult {
    let run = foreman_store::get_run(&app.pool, id).await?.ok_or(ApiError(StatusCode::NOT_FOUND, "no such run".into()))?;
    require(&p, &format!("run:{}:cancel", run.workflow)).map_err(auth_err)?;
    let done = foreman_engine::cancel_run(&app.pool, id, &p.label()).await?;
    Ok(Json(json!({ "cancelled": done })))
}

async fn emit(State(app): State<App>, p: Principal, Path(key): Path<String>, body: Bytes) -> ApiResult {
    require(&p, &format!("event:{key}:emit")).map_err(auth_err)?;
    let payload: Value = if body.is_empty() { json!({}) } else { serde_json::from_slice(&body).map_err(|e| ApiError(StatusCode::BAD_REQUEST, e.to_string()))? };
    let n = foreman_engine::emit_event(&app.pool, &key, payload, &p.label()).await?;
    Ok(Json(json!({ "resolved_waits": n })))
}

async fn list_approvals(State(app): State<App>, p: Principal) -> ApiResult {
    require_human(&p).map_err(auth_err)?;
    let a = foreman_engine::open_approvals(&app.pool, None).await?;
    Ok(Json(serde_json::to_value(a).unwrap_or_default()))
}

/// Resolve an approval. Human-only; with `step_up: true` on the step, the
/// login must be recent (10 minutes).
pub async fn resolve_approval_as(app: &App, p: &Principal, id: Uuid, form: Value) -> Result<Value, ApiError> {
    require_human(p).map_err(auth_err)?;
    let rows = foreman_engine::open_approvals(&app.pool, Some(id)).await?;
    let a = rows.first().ok_or(ApiError(StatusCode::NOT_FOUND, "no such approval".into()))?;
    require(p, &format!("approval:{}:resolve", a.workflow)).map_err(auth_err)?;
    if a.spec.get("step_up").and_then(Value::as_bool) == Some(true)
        && let Principal::User { auth_time, .. } = p
        && chrono::Utc::now() - *auth_time > chrono::Duration::minutes(10)
        && !app.dev_login
    {
        return Err(ApiError(StatusCode::UNAUTHORIZED, "step_up: log in again (fresh authentication required)".into()));
    }
    foreman_engine::resolve_approval(&app.pool, id, form, &p.label()).await.map_err(|e| match e {
        foreman_engine::ResolveError::NotFound => ApiError(StatusCode::NOT_FOUND, e.to_string()),
        foreman_engine::ResolveError::AlreadyResolved => ApiError(StatusCode::CONFLICT, e.to_string()),
        foreman_engine::ResolveError::BadAction(_) => ApiError(StatusCode::UNPROCESSABLE_ENTITY, e.to_string()),
        foreman_engine::ResolveError::Engine(e) => e.into(),
    })
}

async fn resolve_approval(State(app): State<App>, p: Principal, headers: HeaderMap, Path(id): Path<Uuid>, Json(form): Json<Value>) -> ApiResult {
    check_csrf(&p, &headers)?;
    Ok(Json(resolve_approval_as(&app, &p, id, form).await?))
}

/// Cookie-authenticated JSON writes need the session's CSRF token in
/// `X-CSRF-Token`.
fn check_csrf(p: &Principal, headers: &HeaderMap) -> Result<(), ApiError> {
    if let Some(csrf) = p.csrf()
        && csrf != "dev"
        && headers.get("x-csrf-token").and_then(|v| v.to_str().ok()) != Some(csrf)
    {
        return Err(ApiError(StatusCode::FORBIDDEN, "missing or wrong X-CSRF-Token".into()));
    }
    Ok(())
}

async fn list_tokens(State(app): State<App>, p: Principal) -> ApiResult {
    require_human(&p).map_err(auth_err)?;
    if !p.is_admin() {
        return Err(ApiError(StatusCode::FORBIDDEN, "admins only".into()));
    }
    Ok(Json(serde_json::to_value(foreman_store::list_tokens(&app.pool).await?).unwrap_or_default()))
}

#[derive(Deserialize)]
pub struct NewToken {
    pub name: String,
    pub scopes: Vec<String>,
    /// e.g. `90d`
    pub expires_in: Option<String>,
}

pub async fn create_token_as(app: &App, p: &Principal, t: NewToken) -> Result<Value, ApiError> {
    require_human(p).map_err(auth_err)?;
    if !p.is_admin() {
        return Err(ApiError(StatusCode::FORBIDDEN, "admins only".into()));
    }
    if t.scopes.is_empty() || t.name.trim().is_empty() {
        return Err(ApiError(StatusCode::UNPROCESSABLE_ENTITY, "a token needs a name and at least one scope".into()));
    }
    let expires = match t.expires_in.as_deref().filter(|s| !s.is_empty()) {
        Some(d) => {
            let d = humantime::parse_duration(d).map_err(|e| ApiError(StatusCode::UNPROCESSABLE_ENTITY, e.to_string()))?;
            Some(chrono::Utc::now() + chrono::Duration::from_std(d).unwrap_or_default())
        }
        None => None,
    };
    let (id, secret) = foreman_store::create_token(&app.pool, &t.name, &t.scopes, &p.label(), expires).await?;
    foreman_store::audit(&app.pool, &p.label(), "token.create", Some(&id.to_string()), json!({ "name": t.name, "scopes": t.scopes })).await?;
    Ok(json!({ "id": id, "token": secret, "note": "shown once; store it now" }))
}

async fn create_token(State(app): State<App>, p: Principal, headers: HeaderMap, Json(t): Json<NewToken>) -> ApiResult {
    check_csrf(&p, &headers)?;
    Ok(Json(create_token_as(&app, &p, t).await?))
}

async fn revoke_token(State(app): State<App>, p: Principal, headers: HeaderMap, Path(id): Path<Uuid>) -> ApiResult {
    require_human(&p).map_err(auth_err)?;
    check_csrf(&p, &headers)?;
    if !p.is_admin() {
        return Err(ApiError(StatusCode::FORBIDDEN, "admins only".into()));
    }
    let done = foreman_store::revoke_token(&app.pool, id).await?;
    foreman_store::audit(&app.pool, &p.label(), "token.revoke", Some(&id.to_string()), json!({})).await?;
    Ok(Json(json!({ "revoked": done })))
}

/// `/hooks/<workflow>`: forge webhooks signed with a per-workflow secret, or
/// (kind `bearer`) any sender presenting that secret as a bearer token.
/// Forgejo/Gitea send `X-Forgejo-Signature` / `X-Gitea-Signature` (hex
/// HMAC-SHA256 of the body); GitHub sends `X-Hub-Signature-256: sha256=<hex>`.
async fn webhook(State(app): State<App>, Path(workflow): Path<String>, headers: HeaderMap, body: Bytes) -> ApiResult {
    let hook = app.config.webhooks.get(&workflow).ok_or(ApiError(StatusCode::NOT_FOUND, "no webhook for this workflow".into()))?;
    let secret = std::fs::read_to_string(foreman_worker::config::resolve_credential(&hook.secret_file))
        .map_err(|e| ApiError(StatusCode::INTERNAL_SERVER_ERROR, format!("reading webhook secret: {e}")))?;
    let header = |n: &str| headers.get(n).and_then(|v| v.to_str().ok()).map(str::to_owned);
    if hook.kind == "bearer" {
        // Senders that can only add a header (Alertmanager's
        // credentials_file, Cadence channel headers). Digests are compared so
        // the comparison's timing says nothing about the secret.
        let given = header("authorization")
            .and_then(|h| h.strip_prefix("Bearer ").map(|t| t.trim().to_owned()))
            .ok_or(ApiError(StatusCode::UNAUTHORIZED, "missing bearer token".into()))?;
        if crate::auth::hash(&given) != crate::auth::hash(secret.trim()) {
            return Err(ApiError(StatusCode::UNAUTHORIZED, "bad token".into()));
        }
        let payload: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({ "raw": String::from_utf8_lossy(&body) }));
        let input = json!({ "event": "", "payload": payload });
        let opts = TriggerOpts { by: "webhook:bearer".into(), webhook: true, ..Default::default() };
        let out = foreman_engine::trigger(&app.pool, &workflow, input, opts).await?;
        return Ok(Json(serde_json::to_value(out).unwrap_or_default()));
    }
    let given = match hook.kind.as_str() {
        "hmac_github" => header("x-hub-signature-256").and_then(|s| s.strip_prefix("sha256=").map(str::to_owned)),
        _ => header("x-forgejo-signature").or_else(|| header("x-gitea-signature")),
    }
    .ok_or(ApiError(StatusCode::UNAUTHORIZED, "missing signature".into()))?;
    let mut mac = hmac::Hmac::<sha2::Sha256>::new_from_slice(secret.trim().as_bytes()).expect("hmac accepts any key");
    mac.update(&body);
    let given = hex::decode(given.trim()).map_err(|_| ApiError(StatusCode::UNAUTHORIZED, "bad signature".into()))?;
    mac.verify_slice(&given).map_err(|_| ApiError(StatusCode::UNAUTHORIZED, "bad signature".into()))?;
    let payload: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({ "raw": String::from_utf8_lossy(&body) }));
    let event = header("x-forgejo-event").or_else(|| header("x-gitea-event")).or_else(|| header("x-github-event")).unwrap_or_default();
    let delivery = header("x-forgejo-delivery").or_else(|| header("x-gitea-delivery")).or_else(|| header("x-github-delivery"));
    let input = json!({ "event": event, "payload": payload });
    let opts = TriggerOpts { by: format!("webhook:{}", hook.kind), dedup_key: delivery.map(|d| format!("delivery:{d}")), webhook: true, ..Default::default() };
    let out = foreman_engine::trigger(&app.pool, &workflow, input, opts).await?;
    Ok(Json(serde_json::to_value(out).unwrap_or_default()))
}
