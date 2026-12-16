//! OAuth 2.1 for remote MCP clients: claude.ai, Claude Duet and other hosted
//! agents that connect from their own cloud and so cannot be handed the
//! static bearer token.
//!
//! almanac is its own (small) authorization server rather than pointing the
//! clients at authentik, because hosted MCP clients expect what authentik
//! does not offer: dynamic client registration (RFC 7591) and access tokens
//! whose audience is the MCP URL. Who may sign in is still authentik's call:
//! `/oauth/authorize` checks the request and parks it, then sends the browser
//! to `/oauth/consent/<id>`, which sits behind the same forward auth as the
//! web UI (nginx passes the signed-in user as X-Authentik-Username); almanac
//! only adds a consent page on top.
//!
//! The flow, as the MCP authorization spec has it:
//! 1. The client calls /mcp without a token and gets a 401 whose
//!    WWW-Authenticate names the protected resource metadata.
//! 2. It reads that (RFC 9728) and the authorization server metadata
//!    (RFC 8414), registers itself at /oauth/register, and sends the user to
//!    /oauth/authorize with a PKCE S256 challenge.
//! 3. After authentik and the consent page, the code goes back to the
//!    client's (allowlisted) redirect URI; /oauth/token swaps it for an access
//!    token (an hour) and a refresh token (30 days, rotated on every use).
//!
//! Every client is public (PKCE, no secret). Tokens are random strings stored
//! as SHA-256 hashes. A connection (one consent) is a token "family"; the web
//! UI lists them and can revoke one.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use axum::body::Bytes;
use axum::extract::{Form, Path, Query, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use chrono::Utc;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::{PgPool, Row};
use tokio::sync::Mutex;
use uuid::Uuid;

/// The one scope: everything the MCP tools can do.
pub const SCOPE: &str = "almanac";
const ACCESS_TTL_SECS: i64 = 3600;
const REFRESH_TTL_DAYS: i64 = 30;
const CODE_TTL_SECS: i64 = 300;
const CONSENT_TTL: Duration = Duration::from_secs(600);
/// Registration is open to anyone who can reach it, so cap the table; the
/// janitor drops clients that never completed a sign-in.
const MAX_CLIENTS: i64 = 500;
/// Cap on parked authorization requests (the oldest is dropped).
const MAX_PENDING: usize = 1000;

pub struct OAuth {
    /// https://<host>, no trailing slash.
    pub issuer: String,
    redirects: Vec<String>,
    /// Allow http://localhost / 127.0.0.1 / [::1] redirects on any port
    /// (native clients such as Claude Code).
    loopback: bool,
    /// Authorization requests waiting for sign-in and consent, by a random
    /// id (the /oauth/consent/<id> path).
    pending: Mutex<HashMap<String, (Instant, Pending)>>,
}

#[derive(Clone)]
struct Pending {
    client_id: String,
    client_name: String,
    /// Bound to whoever first opens the consent page.
    user: Option<String>,
    /// Issued with the consent page; the form must send it back.
    nonce: Option<String>,
    redirect_uri: String,
    state: Option<String>,
    challenge: String,
}

/// Who an OAuth access token speaks for; put in the request extensions by the
/// /mcp auth middleware.
#[derive(Clone, Debug)]
pub struct Grant {
    pub user: String,
    pub client: String,
}

impl OAuth {
    /// `redirects`: exact redirect URIs clients may register, plus the word
    /// `loopback` to allow native-app loopback redirects.
    pub fn new(issuer: &str, redirects: &[String]) -> Arc<OAuth> {
        Arc::new(OAuth {
            issuer: issuer.trim_end_matches('/').to_owned(),
            loopback: redirects.iter().any(|r| r == "loopback"),
            redirects: redirects.iter().filter(|r| *r != "loopback" && !r.is_empty()).cloned().collect(),
            pending: Mutex::new(HashMap::new()),
        })
    }

    /// The MCP endpoint, exactly as users enter it in their client.
    pub fn resource(&self) -> String {
        format!("{}/mcp", self.issuer)
    }

    pub fn resource_metadata_url(&self) -> String {
        format!("{}/.well-known/oauth-protected-resource/mcp", self.issuer)
    }

    fn redirect_allowed(&self, uri: &str) -> bool {
        self.redirects.iter().any(|r| r == uri) || (self.loopback && is_loopback(uri))
    }
}

fn is_loopback(uri: &str) -> bool {
    url::Url::parse(uri).is_ok_and(|u| u.scheme() == "http" && matches!(u.host_str(), Some("localhost" | "127.0.0.1" | "[::1]")))
}

/// Loopback redirects match whatever the port (RFC 8252 section 7.3): a
/// native app picks a free port for each sign-in.
fn same_redirect(registered: &str, requested: &str) -> bool {
    if registered == requested {
        return true;
    }
    if !(is_loopback(registered) && is_loopback(requested)) {
        return false;
    }
    let strip = |s: &str| {
        url::Url::parse(s)
            .map(|mut u| {
                let _ = u.set_port(None);
                u.to_string()
            })
            .unwrap_or_default()
    };
    strip(registered) == strip(requested)
}

pub fn hash(token: &str) -> String {
    Sha256::digest(token.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

fn random_token(prefix: &str) -> String {
    let mut b = Vec::with_capacity(32);
    b.extend_from_slice(Uuid::new_v4().as_bytes());
    b.extend_from_slice(Uuid::new_v4().as_bytes());
    format!("{prefix}{}", URL_SAFE_NO_PAD.encode(b))
}

fn pkce_s256(verifier: &str) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
}

/// The user authentik signed in (nginx sets the header from the forward-auth
/// subrequest and strips anything the client sent).
fn forwarded_user(headers: &HeaderMap) -> Option<String> {
    headers.get("x-authentik-username").and_then(|h| h.to_str().ok()).map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned)
}

/// Look up an access token presented to /mcp.
pub async fn check_access(pool: &PgPool, token: &str) -> Result<Option<Grant>> {
    let row = sqlx::query(
        "UPDATE oauth_tokens t SET last_used_at = now() FROM oauth_clients c
         WHERE t.token_hash = $1 AND t.kind = 'access' AND t.revoked_at IS NULL AND t.expires_at > now() AND c.client_id = t.client_id
         RETURNING t.username, c.name",
    )
    .bind(hash(token))
    .fetch_optional(pool)
    .await?;
    Ok(row.map(|r| Grant { user: r.get(0), client: r.get(1) }))
}

/// Connections (token families) for the web UI.
pub async fn connections(pool: &PgPool) -> Result<Vec<Value>> {
    let rows = sqlx::query(
        "SELECT t.family, c.name, t.username, min(t.created_at) AS since, max(t.last_used_at) AS last_used,
                bool_or(t.revoked_at IS NULL AND t.expires_at > now()) AS active
         FROM oauth_tokens t JOIN oauth_clients c USING (client_id)
         GROUP BY t.family, c.name, t.username ORDER BY since DESC",
    )
    .fetch_all(pool)
    .await?;
    Ok(rows
        .iter()
        .map(|r| {
            json!({
                "id": r.get::<Uuid, _>("family"),
                "client": r.get::<String, _>("name"),
                "user": r.get::<String, _>("username"),
                "since": r.get::<chrono::DateTime<Utc>, _>("since"),
                "last_used": r.get::<Option<chrono::DateTime<Utc>>, _>("last_used"),
                "active": r.get::<Option<bool>, _>("active").unwrap_or(false),
            })
        })
        .collect())
}

/// Revoke every token of a connection; the client has to sign in again.
pub async fn revoke(pool: &PgPool, family: Uuid) -> Result<u64> {
    Ok(sqlx::query("UPDATE oauth_tokens SET revoked_at = now() WHERE family = $1 AND revoked_at IS NULL").bind(family).execute(pool).await?.rows_affected())
}

/// Hourly cleanup of expired codes and tokens and of abandoned registrations
/// (DCR clients register afresh on every connection attempt).
pub async fn janitor(pool: PgPool) {
    loop {
        for q in [
            "DELETE FROM oauth_codes WHERE expires_at < now()",
            "DELETE FROM oauth_tokens WHERE expires_at < now() - interval '7 days'",
            "DELETE FROM oauth_clients c WHERE created_at < now() - interval '1 day'
             AND NOT EXISTS (SELECT 1 FROM oauth_tokens t WHERE t.client_id = c.client_id)",
        ] {
            if let Err(e) = sqlx::query(q).execute(&pool).await {
                tracing::warn!("oauth cleanup: {e:#}");
            }
        }
        tokio::time::sleep(Duration::from_secs(3600)).await;
    }
}

#[derive(Clone)]
struct St {
    pool: PgPool,
    oauth: Arc<OAuth>,
}

pub fn router(pool: PgPool, oauth: Arc<OAuth>) -> Router {
    let st = St { pool, oauth };
    Router::new()
        .route("/.well-known/oauth-protected-resource", get(resource_metadata))
        .route("/.well-known/oauth-protected-resource/mcp", get(resource_metadata))
        .route("/.well-known/oauth-authorization-server", get(server_metadata))
        .route("/.well-known/openid-configuration", get(server_metadata))
        .route("/oauth/register", post(register))
        .route("/oauth/authorize", get(authorize))
        .route("/oauth/consent/{id}", get(consent).post(decide))
        .route("/oauth/token", post(token))
        .with_state(st)
}

async fn resource_metadata(State(st): State<St>) -> Json<Value> {
    Json(json!({
        "resource": st.oauth.resource(),
        "authorization_servers": [st.oauth.issuer],
        "scopes_supported": [SCOPE],
        "bearer_methods_supported": ["header"],
        "resource_name": "almanac",
    }))
}

async fn server_metadata(State(st): State<St>) -> Json<Value> {
    let i = &st.oauth.issuer;
    Json(json!({
        "issuer": i,
        "authorization_endpoint": format!("{i}/oauth/authorize"),
        "token_endpoint": format!("{i}/oauth/token"),
        "registration_endpoint": format!("{i}/oauth/register"),
        "response_types_supported": ["code"],
        "response_modes_supported": ["query"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
        "token_endpoint_auth_methods_supported": ["none"],
        "scopes_supported": [SCOPE],
        "authorization_response_iss_parameter_supported": true,
    }))
}

fn json_error(status: StatusCode, error: &str, description: &str) -> Response {
    (status, [(header::CACHE_CONTROL, "no-store")], Json(json!({"error": error, "error_description": description}))).into_response()
}

#[derive(Deserialize)]
struct RegisterReq {
    #[serde(default)]
    redirect_uris: Vec<String>,
    #[serde(default)]
    client_name: Option<String>,
}

async fn register(State(st): State<St>, body: Bytes) -> Response {
    let req: RegisterReq = match serde_json::from_slice(&body) {
        Ok(r) => r,
        Err(e) => return json_error(StatusCode::BAD_REQUEST, "invalid_client_metadata", &e.to_string()),
    };
    if req.redirect_uris.is_empty() {
        return json_error(StatusCode::BAD_REQUEST, "invalid_redirect_uri", "redirect_uris is required");
    }
    if let Some(u) = req.redirect_uris.iter().find(|u| !st.oauth.redirect_allowed(u)) {
        return json_error(StatusCode::BAD_REQUEST, "invalid_redirect_uri", &format!("{u} is not a redirect URI almanac accepts"));
    }
    let name: String = req.client_name.unwrap_or_default().chars().filter(|c| !c.is_control()).take(100).collect();
    let name = if name.trim().is_empty() { "unnamed client".to_owned() } else { name };
    let result = async {
        let n: i64 = sqlx::query_scalar("SELECT count(*) FROM oauth_clients").fetch_one(&st.pool).await?;
        if n >= MAX_CLIENTS {
            return Ok(None);
        }
        let id = format!("alm_c_{}", Uuid::new_v4().simple());
        sqlx::query("INSERT INTO oauth_clients (client_id, name, redirect_uris) VALUES ($1, $2, $3)").bind(&id).bind(&name).bind(&req.redirect_uris).execute(&st.pool).await?;
        anyhow::Ok(Some(id))
    }
    .await;
    match result {
        Ok(Some(id)) => (
            StatusCode::CREATED,
            [(header::CACHE_CONTROL, "no-store")],
            Json(json!({
                "client_id": id,
                "client_id_issued_at": Utc::now().timestamp(),
                "client_name": name,
                "redirect_uris": req.redirect_uris,
                "grant_types": ["authorization_code", "refresh_token"],
                "response_types": ["code"],
                "token_endpoint_auth_method": "none",
                "scope": SCOPE,
            })),
        )
            .into_response(),
        Ok(None) => json_error(StatusCode::SERVICE_UNAVAILABLE, "temporarily_unavailable", "too many registered clients; try again later"),
        Err(e) => {
            tracing::error!("oauth register: {e:#}");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, "server_error", "registration failed")
        }
    }
}

#[derive(Deserialize)]
struct AuthorizeQuery {
    response_type: Option<String>,
    client_id: Option<String>,
    redirect_uri: Option<String>,
    state: Option<String>,
    code_challenge: Option<String>,
    code_challenge_method: Option<String>,
    resource: Option<String>,
}

/// Send the browser back to the client with `params` added to its redirect URI.
fn back_to_client(oauth: &OAuth, redirect_uri: &str, state: Option<&str>, params: &[(&str, &str)]) -> Response {
    let Ok(mut u) = url::Url::parse(redirect_uri) else {
        return page(StatusCode::BAD_REQUEST, "Bad redirect", "The app's redirect address is not a valid URL.");
    };
    {
        let mut q = u.query_pairs_mut();
        for (k, v) in params {
            q.append_pair(k, v);
        }
        if let Some(s) = state {
            q.append_pair("state", s);
        }
        q.append_pair("iss", &oauth.issuer);
    }
    (StatusCode::FOUND, [(header::LOCATION, u.to_string()), (header::CACHE_CONTROL, "no-store".to_owned())]).into_response()
}

async fn authorize(State(st): State<St>, Query(q): Query<AuthorizeQuery>) -> Response {
    let Some(client_id) = q.client_id.as_deref() else {
        return page(StatusCode::BAD_REQUEST, "Bad request", "The app did not say who it is (client_id is missing).");
    };
    let row = match sqlx::query("SELECT name, redirect_uris FROM oauth_clients WHERE client_id = $1").bind(client_id).fetch_optional(&st.pool).await {
        Ok(r) => r,
        Err(e) => {
            tracing::error!("oauth authorize: {e:#}");
            return page(StatusCode::INTERNAL_SERVER_ERROR, "Error", "almanac could not read its client list.");
        }
    };
    let Some(row) = row else {
        return page(StatusCode::BAD_REQUEST, "Unknown app", "This app is not registered with almanac (registrations expire after a day unused). Remove the connector and add it again.");
    };
    let name: String = row.get("name");
    let uris: Vec<String> = row.get("redirect_uris");
    let redirect = match &q.redirect_uri {
        Some(r) => uris.iter().any(|u| same_redirect(u, r)).then(|| r.clone()),
        None if uris.len() == 1 => Some(uris[0].clone()),
        None => None,
    };
    let Some(redirect) = redirect else {
        return page(StatusCode::BAD_REQUEST, "Bad redirect", "The app asked to return to an address it did not register.");
    };
    // From here on, errors go back to the client.
    let state = q.state.as_deref();
    if q.response_type.as_deref() != Some("code") {
        return back_to_client(&st.oauth, &redirect, state, &[("error", "unsupported_response_type")]);
    }
    let Some(challenge) = q.code_challenge.clone().filter(|c| !c.is_empty()) else {
        return back_to_client(&st.oauth, &redirect, state, &[("error", "invalid_request"), ("error_description", "PKCE code_challenge is required")]);
    };
    if q.code_challenge_method.as_deref() != Some("S256") {
        return back_to_client(&st.oauth, &redirect, state, &[("error", "invalid_request"), ("error_description", "code_challenge_method must be S256")]);
    }
    if let Some(r) = &q.resource {
        let r = r.trim_end_matches('/');
        if r != st.oauth.resource() && r != st.oauth.issuer {
            return back_to_client(&st.oauth, &redirect, state, &[("error", "invalid_target"), ("error_description", "almanac only issues tokens for its own /mcp")]);
        }
    }

    // Park the request and send the browser to a plain path for sign-in and
    // consent. The forward-auth round trip carries the return address in an
    // unencoded `rd=` parameter, which would cut this query at its first `&`.
    let id = random_token("");
    {
        let mut pending = st.oauth.pending.lock().await;
        pending.retain(|_, (at, _)| at.elapsed() < CONSENT_TTL);
        // This endpoint is public: bound the map by dropping the oldest.
        while pending.len() >= MAX_PENDING {
            let Some(oldest) = pending.iter().min_by_key(|(_, (at, _))| *at).map(|(k, _)| k.clone()) else { break };
            pending.remove(&oldest);
        }
        pending.insert(id.clone(), (Instant::now(), Pending { client_id: client_id.to_owned(), client_name: name, user: None, nonce: None, redirect_uri: redirect, state: q.state.clone(), challenge }));
    }
    (StatusCode::FOUND, [(header::LOCATION, format!("/oauth/consent/{id}")), (header::CACHE_CONTROL, "no-store".to_owned())]).into_response()
}

const EXPIRED: &str = "This request expired or was already answered. Start the connection again from the app.";

/// The consent page, behind forward auth. The first signed-in user to open it
/// owns the request; the form carries a fresh nonce that only this page
/// shows, so knowing the id (whoever started the request does) is not
/// enough to answer it.
async fn consent(State(st): State<St>, headers: HeaderMap, Path(id): Path<String>) -> Response {
    let Some(user) = forwarded_user(&headers) else {
        return page(StatusCode::UNAUTHORIZED, "Not signed in", "This page has to be reached through the authentik sign-in.");
    };
    let nonce = random_token("");
    let (name, redirect) = {
        let mut pending = st.oauth.pending.lock().await;
        let Some((_, p)) = pending.get_mut(&id).filter(|(at, p)| at.elapsed() < CONSENT_TTL && p.user.as_deref().is_none_or(|u| u == user)) else {
            return page(StatusCode::BAD_REQUEST, "Request expired", EXPIRED);
        };
        p.user = Some(user.clone());
        p.nonce = Some(nonce.clone());
        (p.client_name.clone(), p.redirect_uri.clone())
    };
    let target = url::Url::parse(&redirect).ok().and_then(|u| u.host_str().map(str::to_owned)).unwrap_or_default();
    let body = format!(
        r#"<p><b>{name}</b> wants to use almanac as <b>{user}</b>.</p>
<p>It will be able to search, read and change everything in the knowledge graph, run the librarian and read attached documents, until you revoke it on almanac's Connections page.</p>
<p class="dim">You will be sent back to {target}.</p>
<form method="post" action="/oauth/consent/{id}">
<input type="hidden" name="nonce" value="{nonce}">
<button name="decision" value="allow" class="primary">Allow</button>
<button name="decision" value="deny">Deny</button>
</form>"#,
        name = esc(&name),
        user = esc(&user),
        target = esc(&target),
        id = esc(&id),
    );
    page(StatusCode::OK, "Connect to almanac", &body)
}

#[derive(Deserialize)]
struct Decision {
    nonce: String,
    decision: String,
}

async fn decide(State(st): State<St>, headers: HeaderMap, Path(id): Path<String>, Form(d): Form<Decision>) -> Response {
    let Some(user) = forwarded_user(&headers) else {
        return page(StatusCode::UNAUTHORIZED, "Not signed in", "This page has to be reached through the authentik sign-in.");
    };
    let p = {
        let mut pending = st.oauth.pending.lock().await;
        let ok = pending.get(&id).is_some_and(|(at, p)| at.elapsed() < CONSENT_TTL && p.user.as_deref() == Some(user.as_str()) && p.nonce.as_deref() == Some(d.nonce.as_str()));
        if !ok {
            return page(StatusCode::BAD_REQUEST, "Request expired", EXPIRED);
        }
        pending.remove(&id).map(|(_, p)| p)
    };
    let Some(p) = p else {
        return page(StatusCode::BAD_REQUEST, "Request expired", EXPIRED);
    };
    if d.decision != "allow" {
        return back_to_client(&st.oauth, &p.redirect_uri, p.state.as_deref(), &[("error", "access_denied"), ("error_description", "the user declined")]);
    }
    let code = random_token("alm_code_");
    let stored = sqlx::query("INSERT INTO oauth_codes (code_hash, client_id, username, redirect_uri, challenge, scope, expires_at) VALUES ($1, $2, $3, $4, $5, $6, $7)")
        .bind(hash(&code))
        .bind(&p.client_id)
        .bind(&user)
        .bind(&p.redirect_uri)
        .bind(&p.challenge)
        .bind(SCOPE)
        .bind(Utc::now() + chrono::Duration::seconds(CODE_TTL_SECS))
        .execute(&st.pool)
        .await;
    if let Err(e) = stored {
        tracing::error!("oauth code: {e:#}");
        return back_to_client(&st.oauth, &p.redirect_uri, p.state.as_deref(), &[("error", "server_error")]);
    }
    tracing::info!("oauth: {user} allowed client {}", p.client_id);
    back_to_client(&st.oauth, &p.redirect_uri, p.state.as_deref(), &[("code", &code)])
}

#[derive(Deserialize)]
struct TokenReq {
    grant_type: Option<String>,
    code: Option<String>,
    redirect_uri: Option<String>,
    client_id: Option<String>,
    code_verifier: Option<String>,
    refresh_token: Option<String>,
}

/// client_id from the form, or from HTTP Basic (some clients send a public
/// client's id that way with an empty password).
fn client_id(req: &TokenReq, headers: &HeaderMap) -> Option<String> {
    if let Some(c) = &req.client_id {
        return Some(c.clone());
    }
    let basic = headers.get(header::AUTHORIZATION)?.to_str().ok()?.strip_prefix("Basic ")?;
    let decoded = String::from_utf8(STANDARD.decode(basic.trim()).ok()?).ok()?;
    let id = decoded.split(':').next()?;
    let id = url::form_urlencoded::parse(format!("x={id}").as_bytes()).next()?.1.into_owned();
    Some(id)
}

async fn token(State(st): State<St>, headers: HeaderMap, Form(req): Form<TokenReq>) -> Response {
    let client = client_id(&req, &headers);
    let r = match req.grant_type.as_deref() {
        Some("authorization_code") => code_grant(&st.pool, &req, client.as_deref()).await,
        Some("refresh_token") => refresh_grant(&st.pool, &req, client.as_deref()).await,
        _ => return json_error(StatusCode::BAD_REQUEST, "unsupported_grant_type", "use authorization_code or refresh_token"),
    };
    match r {
        Ok(Ok(v)) => (StatusCode::OK, [(header::CACHE_CONTROL, "no-store"), (header::PRAGMA, "no-cache")], Json(v)).into_response(),
        Ok(Err(why)) => json_error(StatusCode::BAD_REQUEST, "invalid_grant", why),
        Err(e) => {
            tracing::error!("oauth token: {e:#}");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, "server_error", "token request failed")
        }
    }
}

type Grantish = Result<std::result::Result<Value, &'static str>>;

async fn code_grant(pool: &PgPool, req: &TokenReq, client: Option<&str>) -> Grantish {
    let (Some(code), Some(verifier)) = (&req.code, &req.code_verifier) else {
        return Ok(Err("code and code_verifier are required"));
    };
    // DELETE ... RETURNING: a code works once, even under concurrent requests.
    let Some(row) = sqlx::query("DELETE FROM oauth_codes WHERE code_hash = $1 RETURNING client_id, username, redirect_uri, challenge, scope, expires_at > now() AS live")
        .bind(hash(code))
        .fetch_optional(pool)
        .await?
    else {
        return Ok(Err("unknown or used code"));
    };
    let owner: String = row.get("client_id");
    if !row.get::<bool, _>("live") {
        return Ok(Err("code expired"));
    }
    if client.is_some_and(|c| c != owner) {
        return Ok(Err("code was issued to another client"));
    }
    if req.redirect_uri.as_deref().is_some_and(|r| r != row.get::<String, _>("redirect_uri")) {
        return Ok(Err("redirect_uri does not match the authorization request"));
    }
    if pkce_s256(verifier) != row.get::<String, _>("challenge") {
        return Ok(Err("PKCE verification failed"));
    }
    Ok(Ok(issue(pool, &owner, &row.get::<String, _>("username"), &row.get::<String, _>("scope"), Uuid::new_v4()).await?))
}

async fn refresh_grant(pool: &PgPool, req: &TokenReq, client: Option<&str>) -> Grantish {
    let Some(rt) = &req.refresh_token else {
        return Ok(Err("refresh_token is required"));
    };
    // Rotation: the presented refresh token is spent here, whatever happens next.
    let Some(row) = sqlx::query(
        "UPDATE oauth_tokens SET revoked_at = now(), last_used_at = now()
         WHERE token_hash = $1 AND kind = 'refresh' AND revoked_at IS NULL AND expires_at > now()
         RETURNING client_id, username, scope, family",
    )
    .bind(hash(rt))
    .fetch_optional(pool)
    .await?
    else {
        return Ok(Err("refresh token is unknown, expired, revoked or already used"));
    };
    let owner: String = row.get("client_id");
    if client.is_some_and(|c| c != owner) {
        return Ok(Err("refresh token was issued to another client"));
    }
    Ok(Ok(issue(pool, &owner, &row.get::<String, _>("username"), &row.get::<String, _>("scope"), row.get("family")).await?))
}

async fn issue(pool: &PgPool, client: &str, user: &str, scope: &str, family: Uuid) -> Result<Value> {
    let access = random_token("alm_at_");
    let refresh = random_token("alm_rt_");
    let now = Utc::now();
    let mut tx = pool.begin().await?;
    for (tok, kind, exp) in [(&access, "access", now + chrono::Duration::seconds(ACCESS_TTL_SECS)), (&refresh, "refresh", now + chrono::Duration::days(REFRESH_TTL_DAYS))] {
        sqlx::query("INSERT INTO oauth_tokens (token_hash, kind, family, client_id, username, scope, expires_at) VALUES ($1, $2, $3, $4, $5, $6, $7)")
            .bind(hash(tok))
            .bind(kind)
            .bind(family)
            .bind(client)
            .bind(user)
            .bind(scope)
            .bind(exp)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    Ok(json!({
        "access_token": access,
        "token_type": "Bearer",
        "expires_in": ACCESS_TTL_SECS,
        "refresh_token": refresh,
        "scope": scope,
    }))
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;").replace('\'', "&#39;")
}

/// A small standalone page (consent and errors). `body` is trusted HTML.
fn page(status: StatusCode, title: &str, body: &str) -> Response {
    let html = format!(
        r#"<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title} · almanac</title>
<style>
:root{{--bg:#f6f5f1;--card:#fff;--fg:#1d1d1b;--dim:#6b6a65;--line:#dedcd4;--accent:#3d5a80;--on-accent:#fff}}
@media (prefers-color-scheme:dark){{:root{{--bg:#181816;--card:#22221f;--fg:#ecebe6;--dim:#9c9b94;--line:#3a3934;--accent:#8fb3e0;--on-accent:#111}}}}
body{{margin:0;background:var(--bg);color:var(--fg);font:16px/1.5 system-ui,sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center}}
main{{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:28px 32px;max-width:460px;margin:16px}}
h1{{font-size:1.25rem;margin:0 0 12px}}.dim{{color:var(--dim);font-size:.9rem}}
form{{display:flex;gap:10px;margin-top:20px}}button{{font:inherit;padding:8px 18px;border-radius:8px;border:1px solid var(--line);background:transparent;color:var(--fg);cursor:pointer}}
button.primary{{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}}
</style></head><body><main><h1>{title}</h1>{body}</main></body></html>"#,
        title = esc(title),
    );
    (status, [(header::CACHE_CONTROL, "no-store")], Html(html)).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redirects() {
        let o = OAuth::new("https://a.example/", &["https://claude.ai/api/mcp/auth_callback".into(), "loopback".into()]);
        assert_eq!(o.issuer, "https://a.example");
        assert!(o.redirect_allowed("https://claude.ai/api/mcp/auth_callback"));
        assert!(!o.redirect_allowed("https://claude.ai/api/mcp/auth_callback/x"));
        assert!(!o.redirect_allowed("https://evil.example/cb"));
        assert!(o.redirect_allowed("http://localhost:33418/callback"));
        assert!(o.redirect_allowed("http://127.0.0.1/callback"));
        assert!(!o.redirect_allowed("https://localhost/callback"));
        assert!(same_redirect("http://localhost:1/callback", "http://localhost:2/callback"));
        assert!(!same_redirect("http://localhost:1/callback", "http://localhost:2/other"));
        assert!(!same_redirect("https://claude.ai/a", "https://claude.ai/b"));
    }

    #[test]
    fn pkce_is_unpadded_base64url_sha256() {
        // Computed independently: base64.urlsafe_b64encode(sha256(v)).rstrip("=") in Python.
        assert_eq!(pkce_s256("dBjftJeZ4CVP-mJ0kG4Bs3LHNVgyUjcKm4LQSb6U9lA"), "7yf9xK3Rfw3OEDi9nYOBU7E6w-fWiM1ET6WkVCpFLJo");
    }
}
