//! MCP over streamable HTTP at /mcp, behind a bearer token: the static one
//! for our own agents, or an OAuth access token (src/oauth.rs) for hosted ones.
//!
//! Most tools work on the graph directly and never call a model. Only `ask`
//! and `remember` run the librarian.

use std::sync::Arc;

use axum::Router;
use axum::extract::{Request, State};
use axum::http::StatusCode;
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{CallToolResult, Icon, Implementation, ServerCapabilities, ServerConfig};
use rmcp::service::RequestContext;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rmcp::transport::streamable_http_server::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, RoleServer, ServerHandler, schemars, tool, tool_handler, tool_router};
use serde::Deserialize;
use serde_json::{Value, json};
use subtle::ConstantTimeEq;
use uuid::Uuid;

use crate::app::App;
use crate::catalog::{Catalog, Shape, valid_name};
use crate::changeset::{self, Meta, Op};
use crate::graph::{self, EventsQuery, FindQuery, NeighborsQuery};
use crate::librarian::{self, Mode};
use crate::search::{self, ResolveQuery, SearchQuery};

fn ok(v: Value) -> Result<CallToolResult, ErrorData> {
    Ok(CallToolResult::structured(v))
}

fn fail(e: impl std::fmt::Display) -> ErrorData {
    ErrorData::internal_error(e.to_string(), None)
}

fn bad(e: impl std::fmt::Display) -> ErrorData {
    ErrorData::invalid_params(e.to_string(), None)
}

/// Who is calling, for revisions and run logs: the MCP client's name, plus
/// the signed-in user for OAuth clients ("mcp:claude-ai@alice").
fn actor(ctx: &RequestContext<RoleServer>) -> String {
    let grant = ctx.extensions.get::<axum::http::request::Parts>().and_then(|p| p.extensions.get::<crate::oauth::Grant>());
    let mut name = ctx.peer.peer_info().map(|i| i.client_info.name.clone()).unwrap_or_default();
    if name.is_empty() {
        name = grant.map(|g| g.client.clone()).unwrap_or_default();
    }
    let base = if name.is_empty() { "mcp".to_owned() } else { format!("mcp:{name}") };
    match grant {
        Some(g) => format!("{base}@{}", g.user),
        None => base,
    }
}

#[derive(Clone)]
pub struct AlmanacMcp {
    app: App,
    #[allow(dead_code)] // read by #[tool_handler]
    tool_router: ToolRouter<Self>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct AskParam {
    /// A question in plain language: "when did I last change the furnace filter?"
    pub question: String,
    /// Anything from your conversation that helps interpret it.
    #[serde(default)]
    pub context: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct RememberParam {
    /// What to record, in plain language: "I replaced the fridge water filter today, $45 from Lowe's."
    pub statement: String,
    #[serde(default)]
    pub context: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct IdParam {
    /// A node id, or an exact name/alias.
    pub id: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct PathParam {
    pub from: String,
    pub to: String,
    #[serde(default)]
    pub max_depth: Option<u32>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct HistoryParam {
    /// Id of a node, edge or event.
    pub id: String,
    #[serde(default)]
    pub limit: Option<i64>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct CatalogParam {
    /// outline (default, compact), json, or typescript (the sandbox SDK declarations).
    #[serde(default)]
    pub format: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct RunCodeParam {
    /// TypeScript function body with `kb` and `session` in scope; `return` the result. See the `catalog` tool with format=typescript for the SDK.
    pub code: String,
    /// Continue a session (keeps `session` variables and the pending changeset). Omit to start one.
    #[serde(default)]
    pub session: Option<String>,
    /// Type-check before running (default true). Type errors come back instead of a result.
    #[serde(default)]
    pub check: Option<bool>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct CommitParam {
    pub session: String,
    /// Why, for the history.
    #[serde(default)]
    pub reason: Option<String>,
    /// Validate only.
    #[serde(default)]
    pub dry_run: Option<bool>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct SessionParam {
    pub session: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ApplyParam {
    /// Operations, applied in order in one transaction. A new node can be referenced by later ops as "tmp:<label>".
    pub ops: Vec<Op>,
    #[serde(default)]
    pub reason: Option<String>,
    /// Validate and show the changes without writing.
    #[serde(default)]
    pub dry_run: Option<bool>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ProposeTypeParam {
    /// trait or type.
    pub kind: String,
    /// lowercase snake_case.
    pub name: String,
    /// {description, traits?, fields: {name: {type, description?, values?, items?, target?, edge?}}, edges?, events?}. Field types: string number integer boolean date datetime enum list object ref.
    pub definition: Value,
    /// Why it is needed; a human approves proposals.
    pub rationale: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ListProposalsParam {
    /// pending (default), approved, rejected or all.
    #[serde(default)]
    pub status: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ListRunsParam {
    #[serde(default)]
    pub limit: Option<i64>,
    /// ask or remember.
    #[serde(default)]
    pub kind: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct RateParam {
    pub run_id: String,
    /// 1 (wrong) to 5 (right).
    pub rating: i32,
    #[serde(default)]
    pub feedback: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct DocSearchParam {
    pub query: String,
    /// Only this store's own search (attached documents are always searched).
    #[serde(default)]
    pub store: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ReadDocParam {
    /// The document node's id.
    pub id: String,
    /// Character offset to start at (default 0).
    #[serde(default)]
    pub offset: Option<usize>,
    /// Characters to return (default 6000, max 20000).
    #[serde(default)]
    pub length: Option<usize>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct AttachDocParam {
    /// Store name (see document_stores).
    pub store: String,
    /// The document's key in that store (for paperless: the document id).
    pub key: String,
    /// Node ids the document is about (the appliance, the contract's parties, ...).
    #[serde(default)]
    pub about: Vec<String>,
    #[serde(default)]
    pub title: Option<String>,
    /// manual, contract, receipt, warranty, policy, ...
    #[serde(default)]
    pub kind: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct UploadDocParam {
    pub filename: String,
    /// The file, base64-encoded (at most 100 MB decoded).
    pub content_base64: String,
    /// Store to put it in (default: the configured default). Check document_stores' capabilities: only stores with OCR can read scans and photos.
    #[serde(default)]
    pub store: Option<String>,
    #[serde(default)]
    pub mime: Option<String>,
    #[serde(default)]
    pub about: Vec<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
pub struct ViewParam {
    /// View name (see list_views).
    pub name: String,
    /// Arguments, as the view describes.
    #[serde(default)]
    pub args: Option<Value>,
}

#[tool_router]
impl AlmanacMcp {
    pub fn new(app: App) -> Self {
        Self { app, tool_router: Self::tool_router() }
    }

    #[tool(description = "Ask the librarian a question in plain language. It writes queries against the graph and answers with the ids it used. Slower (an LLM call); use search/get/find when you know what you want.")]
    async fn ask(&self, Parameters(p): Parameters<AskParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        ok(librarian::run(&self.app, Mode::Ask, &p.question, p.context.as_deref(), &actor(&ctx)).await.map_err(fail)?)
    }

    #[tool(description = "Tell the librarian something to record, in plain language. It finds the right nodes, records the facts in the catalog's structure and commits them, or replies with a QUESTION if it is ambiguous. Returns what was written.")]
    async fn remember(&self, Parameters(p): Parameters<RememberParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        ok(librarian::run(&self.app, Mode::Remember, &p.statement, p.context.as_deref(), &actor(&ctx)).await.map_err(fail)?)
    }

    #[tool(description = "Hybrid keyword + semantic search over every node and event. Returns short cards with ids.")]
    async fn search(&self, Parameters(q): Parameters<SearchQuery>) -> Result<CallToolResult, ErrorData> {
        let (hits, degraded) = search::search(&self.app.pool, &self.app.embedder, &q).await.map_err(fail)?;
        ok(json!({"hits": hits, "degraded": degraded}))
    }

    #[tool(description = "Find the node a name refers to (\"the fridge\", \"Aunt Jane\"): candidates with scores. Use before creating a node, to avoid duplicates.")]
    async fn resolve(&self, Parameters(q): Parameters<ResolveQuery>) -> Result<CallToolResult, ErrorData> {
        ok(json!({"candidates": search::resolve(&self.app.pool, &self.app.embedder, &q, &self.app.catalog().await.unique_fields()).await.map_err(fail)?}))
    }

    #[tool(description = "A node with its props, edges and recent events.")]
    async fn get(&self, Parameters(p): Parameters<IdParam>) -> Result<CallToolResult, ErrorData> {
        let id = graph::node_id(&self.app.pool, &p.id).await.map_err(bad)?;
        ok(graph::get(&self.app.pool, id).await.map_err(fail)?)
    }

    #[tool(description = "Nodes of a type or with a trait, filtered on props, e.g. {\"trait\": \"warrantied\", \"where\": {\"warranty_until\": {\"lt\": \"2027-01-01\"}}}.")]
    async fn find(&self, Parameters(q): Parameters<FindQuery>) -> Result<CallToolResult, ErrorData> {
        ok(json!({"nodes": graph::find(&self.app.pool, &q).await.map_err(bad)?}))
    }

    #[tool(description = "The graph around a node: nodes and edges up to depth 3, optionally by edge type and direction, or as of a date.")]
    async fn neighbors(&self, Parameters(q): Parameters<NeighborsQuery>) -> Result<CallToolResult, ErrorData> {
        ok(graph::neighbors(&self.app.pool, &q).await.map_err(bad)?)
    }

    #[tool(description = "Shortest path between two nodes (ignoring edge direction), or null.")]
    async fn path(&self, Parameters(p): Parameters<PathParam>) -> Result<CallToolResult, ErrorData> {
        ok(json!({"path": graph::path(&self.app.pool, &p.from, &p.to, p.max_depth).await.map_err(bad)?}))
    }

    #[tool(description = "Events (maintenance, repairs, ...) by node, kind, referenced node and date range, newest first.")]
    async fn events(&self, Parameters(q): Parameters<EventsQuery>) -> Result<CallToolResult, ErrorData> {
        ok(json!({"events": graph::events(&self.app.pool, &q).await.map_err(bad)?}))
    }

    #[tool(description = "Change history of a node, edge or event: who changed what, when, before and after.")]
    async fn history(&self, Parameters(p): Parameters<HistoryParam>) -> Result<CallToolResult, ErrorData> {
        let id = match p.id.parse::<Uuid>() {
            Ok(u) => u.to_string(),
            Err(_) => graph::node_id(&self.app.pool, &p.id).await.map_err(bad)?.to_string(),
        };
        ok(json!({"revisions": graph::history(&self.app.pool, &id, p.limit).await.map_err(fail)?}))
    }

    #[tool(description = "The catalog of traits and types: what can be recorded and how. format: outline (default), json, or typescript (the SDK declarations for run_code).")]
    async fn catalog(&self, Parameters(p): Parameters<CatalogParam>) -> Result<CallToolResult, ErrorData> {
        match p.format.as_deref().unwrap_or("outline") {
            "json" => ok(self.app.catalog().await.to_json()),
            "typescript" => ok(json!({"typescript": *self.app.dts().await.1})),
            _ => ok(json!({"outline": self.app.catalog().await.outline()})),
        }
    }

    #[tool(description = "Run TypeScript in a sandbox against the SDK (kb.find/get/resolve/neighbors/events/search, kb.propose.* to queue writes, kb.preview()). Returns the returned value. Writes are only queued: commit them with commit_changeset. Reuse `session` to keep state.")]
    async fn run_code(&self, Parameters(p): Parameters<RunCodeParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let s = self.app.sandbox.session(p.session.as_deref()).await.map_err(bad)?;
        let out = self.app.sandbox.run(&self.app, &s, &p.code, p.check.unwrap_or(true), &actor(&ctx)).await.map_err(fail)?;
        ok(serde_json::to_value(out).map_err(fail)?)
    }

    #[tool(description = "Apply a sandbox session's pending changeset in one transaction (or validate it with dry_run).")]
    async fn commit_changeset(&self, Parameters(p): Parameters<CommitParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let s = self.app.sandbox.session(Some(&p.session)).await.map_err(bad)?;
        let mut s = s.lock().await;
        let dry = p.dry_run.unwrap_or(false);
        let who = actor(&ctx);
        let out = changeset::apply(&self.app.pool, &*self.app.catalog().await, &s.changeset, Meta { actor: &who, reason: p.reason.as_deref().unwrap_or(""), run_id: None }, dry).await.map_err(fail)?;
        if out.committed {
            s.take_changeset();
        }
        ok(serde_json::to_value(out).map_err(fail)?)
    }

    #[tool(description = "Throw away a sandbox session's pending changeset.")]
    async fn discard_changeset(&self, Parameters(p): Parameters<SessionParam>) -> Result<CallToolResult, ErrorData> {
        let s = self.app.sandbox.session(Some(&p.session)).await.map_err(bad)?;
        let n = s.lock().await.take_changeset().len();
        ok(json!({"discarded": n}))
    }

    #[tool(description = "Apply a list of write operations directly, in one transaction: upsert_node, delete_node, relate, end_relation, delete_edge, log_event, delete_event. Validated against the catalog; use dry_run to preview.")]
    async fn apply_changes(&self, Parameters(p): Parameters<ApplyParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let who = actor(&ctx);
        let out = changeset::apply(&self.app.pool, &*self.app.catalog().await, &p.ops, Meta { actor: &who, reason: p.reason.as_deref().unwrap_or(""), run_id: None }, p.dry_run.unwrap_or(false))
            .await
            .map_err(fail)?;
        ok(serde_json::to_value(out).map_err(fail)?)
    }

    #[tool(description = "Saved views: named, reviewed queries for derived facts (maintenance due, a computer's parts and storage, warranties expiring). Also kb.views.<name>(args) in run_code.")]
    async fn list_views(&self) -> Result<CallToolResult, ErrorData> {
        ok(json!({"views": crate::views::list(&self.app)}))
    }

    #[tool(description = "Run a saved view and return its result.")]
    async fn run_view(&self, Parameters(p): Parameters<ViewParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let who = actor(&ctx);
        ok(json!({"result": crate::views::run(&self.app, &p.name, p.args.as_ref().unwrap_or(&json!({})), &who).await.map_err(bad)?}))
    }

    #[tool(description = "The document stores (paperless-ngx, plain files on romeo, ...) and what each can do: upload, its own search, OCR, which file types it can read text from.")]
    async fn document_stores(&self) -> Result<CallToolResult, ErrorData> {
        ok(json!({"stores": self.app.stores.describe(), "default_upload": self.app.stores.default_upload}))
    }

    #[tool(description = "Search documents: the text of documents attached in almanac (chunks, with the document node id) and each store's own search (e.g. Paperless), marking which store hits are already attached.")]
    async fn search_documents(&self, Parameters(p): Parameters<DocSearchParam>) -> Result<CallToolResult, ErrorData> {
        ok(crate::documents::search(&self.app, &p.query, p.store.as_deref(), p.limit.unwrap_or(10).clamp(1, 30)).await.map_err(fail)?)
    }

    #[tool(description = "Read an attached document's extracted text, a window at a time (offset/length in characters; `more` says whether there is more).")]
    async fn read_document(&self, Parameters(p): Parameters<ReadDocParam>) -> Result<CallToolResult, ErrorData> {
        let id: Uuid = p.id.parse().map_err(|_| bad("id is not a UUID"))?;
        ok(crate::documents::read(&self.app.pool, id, p.offset.unwrap_or(0), p.length.unwrap_or(6000)).await.map_err(bad)?)
    }

    #[tool(description = "Attach a document that already exists in a store (e.g. a Paperless document found with search_documents) to nodes. Reuses the document node if it is already attached.")]
    async fn attach_document(&self, Parameters(p): Parameters<AttachDocParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        let who = actor(&ctx);
        let (out, id) = crate::documents::attach(&self.app, crate::documents::AttachArgs { store: &p.store, key: &p.key, about: &p.about, title: p.title.as_deref(), kind: p.kind.as_deref(), filename: None, actor: &who }).await.map_err(bad)?;
        let mut v = serde_json::to_value(out).map_err(fail)?;
        v["node_id"] = json!(id);
        ok(v)
    }

    #[tool(description = "Upload a file into a document store and attach it to nodes. Its text becomes searchable once extracted (seconds; Paperless OCR can take minutes).")]
    async fn upload_document(&self, Parameters(p): Parameters<UploadDocParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        use base64::Engine;
        let bytes = base64::engine::general_purpose::STANDARD.decode(p.content_base64.trim()).map_err(|e| bad(format!("content_base64: {e}")))?;
        let who = actor(&ctx);
        let (out, id) = crate::documents::upload(
            &self.app,
            crate::documents::UploadArgs { store: p.store.as_deref(), filename: &p.filename, mime: p.mime.as_deref(), bytes, about: &p.about, title: p.title.as_deref(), kind: p.kind.as_deref(), actor: &who },
        )
        .await
        .map_err(bad)?;
        let mut v = serde_json::to_value(out).map_err(fail)?;
        v["node_id"] = json!(id);
        ok(v)
    }

    #[tool(description = "Propose a new trait or type for the catalog. It is checked for composition now; a human approves it before it can be used.")]
    async fn propose_type(&self, Parameters(p): Parameters<ProposeTypeParam>, ctx: RequestContext<RoleServer>) -> Result<CallToolResult, ErrorData> {
        if p.kind != "trait" && p.kind != "type" {
            return Err(bad("kind is trait or type"));
        }
        if !valid_name(&p.name) {
            return Err(bad("name: lowercase snake_case"));
        }
        let shape: Shape = serde_json::from_value(p.definition.clone()).map_err(|e| bad(format!("definition: {e}")))?;
        let cat = self.app.catalog().await;
        if (p.kind == "trait" && cat.traits.contains_key(&p.name)) || (p.kind == "type" && cat.types.contains_key(&p.name)) {
            return Err(bad(format!("{} `{}` already exists", p.kind, p.name)));
        }
        let mut traits = cat.traits.clone();
        let mut types = cat.types.clone();
        if p.kind == "trait" {
            traits.insert(p.name.clone(), shape.clone());
        } else {
            types.insert(p.name.clone(), shape.clone());
        }
        if let Err(errs) = Catalog::build(traits, types) {
            return ok(json!({"ok": false, "errors": errs}));
        }
        let id = Uuid::now_v7();
        sqlx::query("INSERT INTO proposals (id, kind, name, definition, rationale, proposed_by) VALUES ($1,$2,$3,$4,$5,$6)")
            .bind(id)
            .bind(&p.kind)
            .bind(&p.name)
            .bind(serde_json::to_value(&shape).map_err(fail)?)
            .bind(&p.rationale)
            .bind(actor(&ctx))
            .execute(&self.app.pool)
            .await
            .map_err(fail)?;
        ok(json!({"ok": true, "proposal_id": id, "status": "pending", "note": "a human approves it with `almanac proposals approve <id>` on romeo"}))
    }

    #[tool(description = "List catalog proposals.")]
    async fn list_proposals(&self, Parameters(p): Parameters<ListProposalsParam>) -> Result<CallToolResult, ErrorData> {
        let status = p.status.unwrap_or_else(|| "pending".into());
        let v = crate::admin::list_proposals(&self.app.pool, &status).await.map_err(fail)?;
        ok(json!({"proposals": v}))
    }

    #[tool(description = "Recent librarian runs (ask/remember) with their status, answers and ratings.")]
    async fn list_runs(&self, Parameters(p): Parameters<ListRunsParam>) -> Result<CallToolResult, ErrorData> {
        let v = crate::admin::list_runs(&self.app.pool, p.limit.unwrap_or(20), p.kind.as_deref()).await.map_err(fail)?;
        ok(json!({"runs": v}))
    }

    #[tool(description = "Rate a librarian run (1 wrong .. 5 right), with optional feedback. Ratings feed future improvements.")]
    async fn rate_run(&self, Parameters(p): Parameters<RateParam>) -> Result<CallToolResult, ErrorData> {
        let id: Uuid = p.run_id.parse().map_err(|_| bad("run_id is not a UUID"))?;
        let ok_ = crate::admin::rate_run(&self.app.pool, id, p.rating, p.feedback.as_deref()).await.map_err(bad)?;
        ok(json!({"ok": ok_}))
    }
}

#[tool_handler]
impl ServerHandler for AlmanacMcp {
    fn get_info(&self) -> ServerConfig {
        // Without icons a hosted client (claude.ai) guesses one from the
        // domain, and for almanac's host that lands on nel.family's. The
        // icon URLs are on the public host and open to everyone at nginx
        // (modules/nixos/almanac.nix), unlike the rest of the web UI.
        let mut info = Implementation::from_build_env().with_title("almanac");
        if let Some(h) = &self.app.public_host {
            info = info.with_website_url(format!("https://{h}/")).with_icons(vec![
                Icon::new(format!("https://{h}/favicon.svg")).with_mime_type("image/svg+xml").with_sizes(vec!["any".into()]),
                Icon::new(format!("https://{h}/apple-touch-icon.png")).with_mime_type("image/png").with_sizes(vec!["180x180".into()]),
            ]);
        }
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build()).with_server_info(info).with_instructions(
            "almanac is the user's personal knowledge graph: people, places, appliances, computers, vehicles, trips, accounts, \
             notes, documents (manuals, contracts: search_documents, read_document), and events such as maintenance. Look things up directly with search, resolve, get, find, neighbors and \
             events. For questions that need several steps, use ask (the librarian) or run_code (TypeScript against the SDK). \
             To record facts, use remember (plain language) or apply_changes (structured; resolve nodes first to avoid \
             duplicates). The catalog tool describes the structure. Never store passwords or secrets.",
        )
    }
}

fn config(app: &App) -> StreamableHttpServerConfig {
    let mut hosts = vec!["localhost".to_owned(), "127.0.0.1".to_owned(), "::1".to_owned()];
    if let Some(h) = &app.public_host {
        hosts.push(h.clone());
    }
    StreamableHttpServerConfig::default().with_allowed_hosts(hosts)
}

#[derive(Clone)]
pub struct Auth {
    /// The static token for our own agents (`almanac bridge`).
    pub token: Option<Arc<String>>,
    /// OAuth for hosted clients (claude.ai, Claude Duet), when enabled.
    pub oauth: Option<Arc<crate::oauth::OAuth>>,
    pub pool: sqlx::PgPool,
}

async fn require_token(State(auth): State<Auth>, mut req: Request, next: Next) -> Response {
    if auth.token.is_none() && auth.oauth.is_none() {
        return next.run(req).await;
    }
    let presented = req.headers().get(axum::http::header::AUTHORIZATION).and_then(|h| h.to_str().ok()).and_then(|h| h.strip_prefix("Bearer ")).unwrap_or("").to_owned();
    if let Some(token) = &auth.token {
        if !presented.is_empty() && bool::from(presented.as_bytes().ct_eq(token.as_bytes())) {
            return next.run(req).await;
        }
    }
    let Some(oauth) = &auth.oauth else {
        return (StatusCode::UNAUTHORIZED, "almanac needs a bearer token").into_response();
    };
    if !presented.is_empty() {
        match crate::oauth::check_access(&auth.pool, &presented).await {
            Ok(Some(grant)) => {
                req.extensions_mut().insert(grant);
                return next.run(req).await;
            }
            Ok(None) => {}
            Err(e) => {
                tracing::error!("oauth token check: {e:#}");
                return (StatusCode::SERVICE_UNAVAILABLE, "token check failed").into_response();
            }
        }
    }
    // A 401 with resource_metadata is what starts an MCP client's OAuth flow.
    let mut challenge = format!("Bearer resource_metadata=\"{}\", scope=\"{}\"", oauth.resource_metadata_url(), crate::oauth::SCOPE);
    if !presented.is_empty() {
        challenge.push_str(", error=\"invalid_token\"");
    }
    (StatusCode::UNAUTHORIZED, [(axum::http::header::WWW_AUTHENTICATE, challenge)], "almanac needs a bearer token").into_response()
}

pub fn router(app: &App, auth: Auth) -> Router {
    let svc = {
        let app2 = app.clone();
        StreamableHttpService::new(move || Ok(AlmanacMcp::new(app2.clone())), Arc::new(LocalSessionManager::default()), config(app))
    };
    Router::new().nest_service("/mcp", Router::new().fallback_service(svc).layer(axum::middleware::from_fn_with_state(auth, require_token)))
}
