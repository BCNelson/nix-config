//! The web UI (one embedded page) and the JSON API behind it, under /api.
//!
//! Auth: the API accepts the MCP bearer token, or a request that nginx has
//! passed through authentik forward auth (nginx sets X-Authentik-Username from
//! the auth subrequest, overwriting anything the client sent). The server
//! listens on loopback only, so that header can only come from nginx or from a
//! local process on the host.

use std::collections::HashMap;
use std::sync::Arc;

use axum::extract::{Path, Query, Request, State};
use axum::http::{StatusCode, header};
use axum::middleware::Next;
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::Row;
use subtle::ConstantTimeEq;
use uuid::Uuid;

use crate::app::App;
use crate::changeset::{self, Meta, Op};
use crate::graph::{self, EventsQuery, FindQuery};
use crate::librarian::{self, Mode};
use crate::search::{self, ResolveQuery, SearchQuery};

#[derive(Clone)]
struct WebState {
    app: App,
    token: Option<Arc<String>>,
    /// No token configured: local testing, everything is open.
    open: bool,
}

#[derive(Clone)]
struct Who(String);

struct ApiError(StatusCode, String);

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error": self.1}))).into_response()
    }
}

fn bad(e: impl std::fmt::Display) -> ApiError {
    ApiError(StatusCode::BAD_REQUEST, format!("{e:#}"))
}

fn internal(e: impl std::fmt::Display) -> ApiError {
    ApiError(StatusCode::INTERNAL_SERVER_ERROR, format!("{e:#}"))
}

type ApiResult = Result<Json<Value>, ApiError>;

async fn auth(State(st): State<WebState>, mut req: Request, next: Next) -> Response {
    let user = req.headers().get("x-authentik-username").and_then(|h| h.to_str().ok()).filter(|s| !s.is_empty()).map(str::to_owned);
    let bearer = req.headers().get(header::AUTHORIZATION).and_then(|h| h.to_str().ok()).and_then(|h| h.strip_prefix("Bearer ")).map(str::to_owned);
    let who = if let Some(u) = user {
        Some(format!("web:{u}"))
    } else if let (Some(b), Some(t)) = (bearer, &st.token) {
        bool::from(b.as_bytes().ct_eq(t.as_bytes())).then(|| "web:token".to_owned())
    } else if st.open {
        Some("web".to_owned())
    } else {
        None
    };
    match who {
        Some(w) => {
            req.extensions_mut().insert(Who(w));
            next.run(req).await
        }
        None => ApiError(StatusCode::UNAUTHORIZED, "sign in through authentik, or send the bearer token".into()).into_response(),
    }
}

pub fn router(app: &App, token: Option<Arc<String>>) -> Router {
    let st = WebState { app: app.clone(), open: token.is_none(), token };
    let api = Router::new()
        .route("/api/me", get(me))
        .route("/api/catalog", get(catalog))
        .route("/api/stats", get(stats))
        .route("/api/search", get(search_h))
        .route("/api/resolve", get(resolve_h))
        .route("/api/nodes", get(nodes))
        .route("/api/nodes/{id}", get(node))
        .route("/api/events", get(events_h))
        .route("/api/history/{id}", get(history_h))
        .route("/api/recent", get(recent))
        .route("/api/apply", post(apply))
        .route("/api/ask", post(ask))
        .route("/api/remember", post(remember))
        .route("/api/runs", get(runs))
        .route("/api/runs/{id}/rate", post(rate))
        .route("/api/proposals", get(proposals))
        .route("/api/stores", get(stores_h))
        .route("/api/views", get(views_list))
        .route("/api/views/{name}", post(views_run))
        .route("/api/migrations", get(migrations_h))
        .route("/api/connections", get(connections_h))
        .route("/api/connections/{id}/revoke", post(revoke_h))
        .route("/api/documents/search", get(doc_search))
        .route("/api/documents/upload", post(doc_upload).layer(axum::extract::DefaultBodyLimit::max(crate::documents::MAX_UPLOAD + 1024 * 1024)))
        .route("/api/documents/attach", post(doc_attach))
        .route("/api/documents/{id}/file", get(doc_file))
        .route("/api/documents/{id}/thumb", get(doc_thumb))
        .route("/api/documents/{id}/text", get(doc_text))
        .route("/api/documents/{id}/reextract", post(doc_reextract))
        .layer(axum::middleware::from_fn_with_state(st.clone(), auth))
        .with_state(st);
    Router::new().route("/", get(index)).route("/favicon.svg", get(favicon)).merge(api)
}

async fn index() -> impl IntoResponse {
    ([(header::CACHE_CONTROL, "no-cache")], Html(include_str!("../web/index.html")))
}

async fn favicon() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "image/svg+xml")],
        r##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="7" fill="#2f6f5e"/><path d="M9 8h10a4 4 0 0 1 4 4v12H13a4 4 0 0 1-4-4z" fill="#f4efe4"/><path d="M13 13h6M13 17h6" stroke="#2f6f5e" stroke-width="2"/></svg>"##,
    )
}

async fn me(axum::Extension(who): axum::Extension<Who>, State(st): State<WebState>) -> ApiResult {
    Ok(Json(json!({"actor": who.0, "librarian": st.app.llm.as_ref().map(|l| l.model.clone())})))
}

async fn catalog(State(st): State<WebState>) -> ApiResult {
    Ok(Json(st.app.catalog().await.to_json()))
}

async fn stats(State(st): State<WebState>) -> ApiResult {
    let pool = &st.app.pool;
    let types = sqlx::query("SELECT type, count(*) AS n FROM nodes WHERE deleted_at IS NULL GROUP BY type ORDER BY type").fetch_all(pool).await.map_err(internal)?;
    let counts = sqlx::query(
        "SELECT (SELECT count(*) FROM nodes WHERE deleted_at IS NULL) AS nodes,
                (SELECT count(*) FROM edges WHERE deleted_at IS NULL) AS edges,
                (SELECT count(*) FROM events WHERE deleted_at IS NULL) AS events,
                (SELECT count(*) FROM docs WHERE embedding IS NULL) AS pending_embeddings,
                (SELECT count(*) FROM proposals WHERE status = 'pending') AS pending_proposals",
    )
    .fetch_one(pool)
    .await
    .map_err(internal)?;
    Ok(Json(json!({
        "types": types.iter().map(|r| json!({"type": r.get::<String, _>("type"), "count": r.get::<i64, _>("n")})).collect::<Vec<_>>(),
        "nodes": counts.get::<i64, _>("nodes"),
        "edges": counts.get::<i64, _>("edges"),
        "events": counts.get::<i64, _>("events"),
        "pending_embeddings": counts.get::<i64, _>("pending_embeddings"),
        "pending_proposals": counts.get::<i64, _>("pending_proposals"),
    })))
}

#[derive(Deserialize)]
struct Q {
    q: String,
    #[serde(default)]
    mode: Option<String>,
    #[serde(default, rename = "type")]
    type_: Option<String>,
    #[serde(default)]
    limit: Option<i64>,
}

async fn search_h(State(st): State<WebState>, Query(q): Query<Q>) -> ApiResult {
    let sq = SearchQuery { text: q.q, mode: q.mode, type_: q.type_, trait_: None, limit: Some(q.limit.unwrap_or(20)) };
    let (hits, degraded) = search::search(&st.app.pool, &st.app.embedder, &sq).await.map_err(internal)?;
    Ok(Json(json!({"hits": hits, "degraded": degraded})))
}

async fn resolve_h(State(st): State<WebState>, Query(q): Query<Q>) -> ApiResult {
    let rq = ResolveQuery { name: q.q, type_: q.type_, trait_: None, limit: Some(q.limit.unwrap_or(8)) };
    Ok(Json(json!({"candidates": search::resolve(&st.app.pool, &st.app.embedder, &rq, &st.app.catalog().await.unique_fields()).await.map_err(internal)?})))
}

async fn nodes(State(st): State<WebState>, Query(p): Query<HashMap<String, String>>) -> ApiResult {
    let q = FindQuery {
        type_: p.get("type").cloned().filter(|s| !s.is_empty()),
        trait_: p.get("trait").cloned().filter(|s| !s.is_empty()),
        r#where: None,
        name: p.get("name").cloned().filter(|s| !s.is_empty()),
        order_by: p.get("order_by").cloned().filter(|s| !s.is_empty()),
        limit: p.get("limit").and_then(|l| l.parse().ok()),
    };
    Ok(Json(json!({"nodes": graph::find(&st.app.pool, &q).await.map_err(bad)?})))
}

async fn node(State(st): State<WebState>, Path(id): Path<String>) -> ApiResult {
    let id = graph::node_id(&st.app.pool, &id).await.map_err(|e| ApiError(StatusCode::NOT_FOUND, format!("{e:#}")))?;
    Ok(Json(graph::get(&st.app.pool, id).await.map_err(|e| ApiError(StatusCode::NOT_FOUND, format!("{e:#}")))?))
}

async fn events_h(State(st): State<WebState>, Query(p): Query<HashMap<String, String>>) -> ApiResult {
    let q = EventsQuery {
        node: p.get("node").cloned(),
        kind: p.get("kind").cloned().filter(|s| !s.is_empty()),
        ref_: p.get("ref").cloned(),
        since: p.get("since").cloned().filter(|s| !s.is_empty()),
        until: p.get("until").cloned().filter(|s| !s.is_empty()),
        limit: p.get("limit").and_then(|l| l.parse().ok()),
    };
    Ok(Json(json!({"events": graph::events(&st.app.pool, &q).await.map_err(bad)?})))
}

async fn history_h(State(st): State<WebState>, Path(id): Path<String>) -> ApiResult {
    Ok(Json(json!({"revisions": graph::history(&st.app.pool, &id, Some(100)).await.map_err(internal)?})))
}

/// The latest changes across the graph, with the names of what they touched.
async fn recent(State(st): State<WebState>) -> ApiResult {
    let rows = sqlx::query(
        "SELECT r.id, r.entity_kind, r.entity_id, r.op, r.actor, r.reason, r.at,
                CASE r.entity_kind
                  WHEN 'node' THEN (SELECT jsonb_build_object('id', n.id, 'name', n.name, 'type', n.type) FROM nodes n WHERE n.id::text = r.entity_id)
                  WHEN 'event' THEN (SELECT jsonb_build_object('id', n.id, 'name', n.name, 'type', n.type, 'kind', e.kind) FROM events e JOIN nodes n ON n.id = e.node_id WHERE e.id::text = r.entity_id)
                  WHEN 'edge' THEN (SELECT jsonb_build_object('id', s.id, 'name', s.name, 'type', s.type, 'edge', e.type, 'other', d.name) FROM edges e JOIN nodes s ON s.id = e.src JOIN nodes d ON d.id = e.dst WHERE e.id::text = r.entity_id)
                END AS subject
           FROM revisions r ORDER BY r.id DESC LIMIT 40",
    )
    .fetch_all(&st.app.pool)
    .await
    .map_err(internal)?;
    Ok(Json(json!({"revisions": rows.iter().map(|r| json!({
        "id": r.get::<i64, _>("id"),
        "entity_kind": r.get::<String, _>("entity_kind"),
        "entity_id": r.get::<String, _>("entity_id"),
        "op": r.get::<String, _>("op"),
        "actor": r.get::<String, _>("actor"),
        "reason": r.get::<String, _>("reason"),
        "at": r.get::<chrono::DateTime<chrono::Utc>, _>("at"),
        "subject": r.get::<Option<Value>, _>("subject"),
    })).collect::<Vec<_>>()})))
}

#[derive(Deserialize)]
struct ApplyBody {
    ops: Vec<Op>,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    dry_run: Option<bool>,
}

async fn apply(State(st): State<WebState>, axum::Extension(who): axum::Extension<Who>, Json(b): Json<ApplyBody>) -> ApiResult {
    let out = changeset::apply(&st.app.pool, &*st.app.catalog().await, &b.ops, Meta { actor: &who.0, reason: b.reason.as_deref().unwrap_or("edited in the web UI"), run_id: None }, b.dry_run.unwrap_or(false))
        .await
        .map_err(internal)?;
    Ok(Json(serde_json::to_value(out).map_err(internal)?))
}

#[derive(Deserialize)]
struct TextBody {
    text: String,
}

async fn ask(State(st): State<WebState>, axum::Extension(who): axum::Extension<Who>, Json(b): Json<TextBody>) -> ApiResult {
    Ok(Json(librarian::run(&st.app, Mode::Ask, &b.text, None, &who.0).await.map_err(internal)?))
}

async fn remember(State(st): State<WebState>, axum::Extension(who): axum::Extension<Who>, Json(b): Json<TextBody>) -> ApiResult {
    Ok(Json(librarian::run(&st.app, Mode::Remember, &b.text, None, &who.0).await.map_err(internal)?))
}

async fn runs(State(st): State<WebState>) -> ApiResult {
    Ok(Json(json!({"runs": crate::admin::list_runs(&st.app.pool, 50, None).await.map_err(internal)?})))
}

#[derive(Deserialize)]
struct RateBody {
    rating: i32,
    #[serde(default)]
    feedback: Option<String>,
}

async fn rate(State(st): State<WebState>, Path(id): Path<Uuid>, Json(b): Json<RateBody>) -> ApiResult {
    let ok = crate::admin::rate_run(&st.app.pool, id, b.rating, b.feedback.as_deref()).await.map_err(bad)?;
    Ok(Json(json!({"ok": ok})))
}

async fn proposals(State(st): State<WebState>) -> ApiResult {
    Ok(Json(json!({"proposals": crate::admin::list_proposals(&st.app.pool, "all").await.map_err(internal)?})))
}

// ---------------------------------------------------------------------------
// Documents

async fn stores_h(State(st): State<WebState>) -> ApiResult {
    Ok(Json(json!({"stores": st.app.stores.describe(), "default_upload": st.app.stores.default_upload})))
}

async fn doc_search(State(st): State<WebState>, Query(p): Query<HashMap<String, String>>) -> ApiResult {
    let q = p.get("q").cloned().unwrap_or_default();
    Ok(Json(crate::documents::search(&st.app, &q, p.get("store").map(String::as_str).filter(|s| !s.is_empty()), 15).await.map_err(internal)?))
}

fn outcome(out: changeset::Outcome, id: Option<Uuid>) -> ApiResult {
    let mut v = serde_json::to_value(out).map_err(internal)?;
    v["node_id"] = json!(id);
    Ok(Json(v))
}

async fn doc_upload(State(st): State<WebState>, axum::Extension(who): axum::Extension<Who>, mut mp: axum::extract::Multipart) -> ApiResult {
    let (mut file, mut filename, mut mime) = (None, String::new(), None);
    let (mut store, mut title, mut kind, mut about) = (None, None, None, Vec::new());
    while let Some(field) = mp.next_field().await.map_err(bad)? {
        match field.name().unwrap_or("") {
            "file" => {
                filename = field.file_name().unwrap_or("upload").to_owned();
                mime = field.content_type().map(str::to_owned);
                file = Some(field.bytes().await.map_err(bad)?.to_vec());
            }
            "store" => store = Some(field.text().await.map_err(bad)?).filter(|s| !s.is_empty()),
            "title" => title = Some(field.text().await.map_err(bad)?).filter(|s| !s.is_empty()),
            "kind" => kind = Some(field.text().await.map_err(bad)?).filter(|s| !s.is_empty()),
            "about" => about.push(field.text().await.map_err(bad)?),
            _ => {}
        }
    }
    let bytes = file.ok_or_else(|| bad("no file"))?;
    let (out, id) = crate::documents::upload(
        &st.app,
        crate::documents::UploadArgs { store: store.as_deref(), filename: &filename, mime: mime.as_deref(), bytes, about: &about, title: title.as_deref(), kind: kind.as_deref(), actor: &who.0 },
    )
    .await
    .map_err(bad)?;
    outcome(out, id)
}

#[derive(Deserialize)]
struct AttachBody {
    store: String,
    key: String,
    #[serde(default)]
    about: Vec<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    kind: Option<String>,
}

async fn doc_attach(State(st): State<WebState>, axum::Extension(who): axum::Extension<Who>, Json(b): Json<AttachBody>) -> ApiResult {
    let (out, id) = crate::documents::attach(
        &st.app,
        crate::documents::AttachArgs { store: &b.store, key: &b.key, about: &b.about, title: b.title.as_deref(), kind: b.kind.as_deref(), filename: None, actor: &who.0 },
    )
    .await
    .map_err(bad)?;
    outcome(out, id)
}

async fn doc_node(st: &WebState, id: &str) -> Result<(String, String, Option<String>), ApiError> {
    let id: Uuid = id.parse().map_err(|_| bad("not an id"))?;
    let r = sqlx::query("SELECT props FROM nodes WHERE id = $1 AND type = 'document' AND deleted_at IS NULL")
        .bind(id)
        .fetch_optional(&st.app.pool)
        .await
        .map_err(internal)?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "no such document".into()))?;
    let p: Value = r.get("props");
    let store = p.get("store").and_then(Value::as_str).ok_or_else(|| bad("document has no store"))?.to_owned();
    let key = p.get("key").and_then(Value::as_str).ok_or_else(|| bad("document has no key"))?.to_owned();
    Ok((store, key, p.get("filename").and_then(Value::as_str).map(str::to_owned)))
}

/// Stream the file through almanac, so the browser never needs the store's
/// credentials. `?inline=1` shows it in the browser (PDF viewer).
async fn doc_file(State(st): State<WebState>, Path(id): Path<String>, Query(p): Query<HashMap<String, String>>) -> Result<Response, ApiError> {
    let (store, key, filename) = doc_node(&st, &id).await?;
    let f = st.app.stores.get(&store).map_err(bad)?.fetch(&key).await.map_err(internal)?;
    let name = filename.or(f.filename).unwrap_or(key).replace(['"', '\\', '\r', '\n'], "_");
    // Only types browsers render passively are shown inline; anything else
    // (HTML, SVG, ...) is a download, so a stored file never runs as part of
    // this origin. PDFs cannot carry a CSP sandbox: browsers then refuse to
    // render them at all.
    let passive = ["application/pdf", "image/png", "image/jpeg", "image/gif", "image/webp", "text/plain"].contains(&f.mime.split(';').next().unwrap_or("").trim());
    let disposition = if p.contains_key("inline") && passive { "inline" } else { "attachment" };
    let mut resp = (
        [
            (header::CONTENT_TYPE, f.mime),
            (header::CONTENT_DISPOSITION, format!("{disposition}; filename=\"{name}\"")),
            (header::HeaderName::from_static("x-content-type-options"), "nosniff".to_owned()),
        ],
        f.bytes,
    )
        .into_response();
    if !passive {
        resp.headers_mut().insert(header::CONTENT_SECURITY_POLICY, header::HeaderValue::from_static("sandbox"));
    }
    Ok(resp)
}

async fn doc_thumb(State(st): State<WebState>, Path(id): Path<String>) -> Result<Response, ApiError> {
    let (store, key, filename) = doc_node(&st, &id).await?;
    let thumb = match st.app.stores.get(&store) {
        Ok(s) => s.thumbnail(&key).await.ok().flatten(),
        Err(_) => None,
    };
    match thumb {
        Some(t) => Ok(([(header::CONTENT_TYPE, t.mime), (header::CACHE_CONTROL, "max-age=3600".to_owned())], t.bytes).into_response()),
        // Stores without thumbnails: a page with the file's extension.
        None => {
            let ext: String = filename.as_deref().unwrap_or(&key).rsplit_once('.').map(|(_, e)| e).unwrap_or("file").chars().filter(char::is_ascii_alphanumeric).take(4).collect::<String>().to_uppercase();
            let svg = format!(
                r##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 42 54"><path d="M2 2h26l12 12v38H2z" fill="#efe9dc" stroke="#c9c1b0" stroke-width="1.5"/><path d="M28 2v12h12" fill="none" stroke="#c9c1b0" stroke-width="1.5"/><text x="21" y="38" font-family="sans-serif" font-size="10" font-weight="700" fill="#2f6f5e" text-anchor="middle">{ext}</text></svg>"##
            );
            Ok(([(header::CONTENT_TYPE, "image/svg+xml".to_owned()), (header::CACHE_CONTROL, "max-age=3600".to_owned())], svg).into_response())
        }
    }
}

async fn doc_text(State(st): State<WebState>, Path(id): Path<Uuid>, Query(p): Query<HashMap<String, String>>) -> ApiResult {
    let offset = p.get("offset").and_then(|o| o.parse().ok()).unwrap_or(0);
    let length = p.get("length").and_then(|o| o.parse().ok()).unwrap_or(4000);
    let mut v = crate::documents::read(&st.app.pool, id, offset, length).await.map_err(bad)?;
    let r = sqlx::query("SELECT chunks, extracted_at FROM doc_text WHERE node_id = $1").bind(id).fetch_optional(&st.app.pool).await.map_err(internal)?;
    if let Some(r) = r {
        v["chunks"] = json!(r.get::<i32, _>("chunks"));
        v["extracted_at"] = json!(r.get::<chrono::DateTime<chrono::Utc>, _>("extracted_at"));
    }
    if let Some(store) = v.pointer("/props/store").and_then(Value::as_str).and_then(|s| st.app.stores.get(s).ok()) {
        v["store_caps"] = serde_json::to_value(store.caps()).map_err(internal)?;
    }
    Ok(Json(v))
}

async fn doc_reextract(State(st): State<WebState>, Path(id): Path<Uuid>) -> ApiResult {
    sqlx::query("DELETE FROM doc_text WHERE node_id = $1").bind(id).execute(&st.app.pool).await.map_err(internal)?;
    let _ = sqlx::query("SELECT pg_notify('almanac_docs', '')").execute(&st.app.pool).await;
    Ok(Json(json!({"ok": true})))
}

// ---------------------------------------------------------------------------
// Views and migrations

async fn views_list(State(st): State<WebState>) -> ApiResult {
    Ok(Json(json!({"views": crate::views::list(&st.app)})))
}

async fn views_run(State(st): State<WebState>, axum::Extension(who): axum::Extension<Who>, Path(name): Path<String>, Json(args): Json<Value>) -> ApiResult {
    Ok(Json(json!({"result": crate::views::run(&st.app, &name, &args, &who.0).await.map_err(bad)?})))
}

async fn migrations_h(State(st): State<WebState>) -> ApiResult {
    Ok(Json(json!({"applied": crate::views::applied(&st.app.pool).await.map_err(internal)?})))
}

/// OAuth connections (claude.ai, Claude Duet, ...); empty when OAuth is off.
async fn connections_h(State(st): State<WebState>) -> ApiResult {
    Ok(Json(json!({"connections": crate::oauth::connections(&st.app.pool).await.map_err(internal)?})))
}

async fn revoke_h(State(st): State<WebState>, axum::Extension(who): axum::Extension<Who>, Path(id): Path<Uuid>) -> ApiResult {
    let n = crate::oauth::revoke(&st.app.pool, id).await.map_err(internal)?;
    tracing::info!("{} revoked oauth connection {id} ({n} tokens)", who.0);
    Ok(Json(json!({"revoked": n})))
}
