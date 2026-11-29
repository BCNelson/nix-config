//! Principals and scopes.
//!
//! Every request resolves to at most one principal:
//! * `Authorization: Bearer fm_…` — a foreman API token with explicit scopes;
//! * `Authorization: Bearer <JWT>` — an Authentik-issued access token for a
//!   machine (client_credentials), mapped to a role by its groups;
//! * the `foreman_session` cookie — a human who logged in through OIDC.
//!
//! Routes ask for a scope (`workflow:<name>:trigger`, `run:<workflow>:read`,
//! …) or for a human (`require_human`): secrets, tokens and approvals are
//! human-only areas that no token can reach.

use std::sync::Arc;

use axum::extract::{FromRequestParts, OptionalFromRequestParts};
use axum::http::StatusCode;
use axum::http::request::Parts;
use axum::response::{IntoResponse, Response};
use axum_extra::extract::CookieJar;
use chrono::{DateTime, Utc};
use rand::RngCore;
use serde::Serialize;
use sha2::{Digest, Sha256};
use tokio::sync::RwLock;

use crate::app::App;

pub const SESSION_COOKIE: &str = "foreman_session";

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Principal {
    User {
        subject: String,
        name: Option<String>,
        email: Option<String>,
        roles: Vec<String>,
        csrf: String,
        auth_time: DateTime<Utc>,
    },
    Token {
        id: String,
        name: String,
        scopes: Vec<String>,
    },
    Machine {
        subject: String,
        roles: Vec<String>,
    },
}

/// What each role may do. `admin` additionally manages tokens.
fn role_scopes(role: &str) -> &'static [&'static str] {
    match role {
        "admin" => &["admin"],
        "operator" => &[
            "workflow:*:read",
            "workflow:*:trigger",
            "workflow:*:register",
            "run:*:read",
            "run:*:cancel",
            "event:*:emit",
            "approval:*:resolve",
        ],
        "viewer" => &["workflow:*:read", "run:*:read"],
        _ => &[],
    }
}

impl Principal {
    /// `user:<sub>`, `token:<name>`, `machine:<sub>`: what audit logs record.
    pub fn label(&self) -> String {
        match self {
            Self::User { subject, name, .. } => format!("user:{}", name.as_deref().unwrap_or(subject)),
            Self::Token { name, .. } => format!("token:{name}"),
            Self::Machine { subject, .. } => format!("machine:{subject}"),
        }
    }

    pub fn scopes(&self) -> Vec<String> {
        match self {
            Self::Token { scopes, .. } => scopes.clone(),
            Self::User { roles, .. } | Self::Machine { roles, .. } => {
                roles.iter().flat_map(|r| role_scopes(r).iter().map(|s| (*s).to_owned())).collect()
            }
        }
    }

    pub fn allows(&self, scope: &str) -> bool {
        foreman_store::scope_allows(&self.scopes(), scope)
    }

    pub fn is_human(&self) -> bool {
        matches!(self, Self::User { .. })
    }

    pub fn is_admin(&self) -> bool {
        matches!(self, Self::User { roles, .. } if roles.iter().any(|r| r == "admin"))
    }

    pub fn csrf(&self) -> Option<&str> {
        match self {
            Self::User { csrf, .. } => Some(csrf),
            _ => None,
        }
    }
}

#[derive(Debug)]
pub enum AuthError {
    Unauthenticated,
    Forbidden(String),
    HumanOnly,
    Internal(String),
}

impl IntoResponse for AuthError {
    fn into_response(self) -> Response {
        let (code, msg) = match self {
            Self::Unauthenticated => (StatusCode::UNAUTHORIZED, "authentication required".to_owned()),
            Self::Forbidden(s) => (StatusCode::FORBIDDEN, format!("missing scope `{s}`")),
            Self::HumanOnly => (StatusCode::FORBIDDEN, "this action needs a logged-in human (tokens cannot do it)".to_owned()),
            Self::Internal(e) => (StatusCode::INTERNAL_SERVER_ERROR, e),
        };
        (code, axum::Json(serde_json::json!({ "error": msg }))).into_response()
    }
}

pub fn require(p: &Principal, scope: &str) -> Result<(), AuthError> {
    if p.allows(scope) { Ok(()) } else { Err(AuthError::Forbidden(scope.to_owned())) }
}

pub fn require_human(p: &Principal) -> Result<(), AuthError> {
    if p.is_human() { Ok(()) } else { Err(AuthError::HumanOnly) }
}

pub fn hash(s: &str) -> Vec<u8> {
    Sha256::digest(s.as_bytes()).to_vec()
}

pub fn random_token(bytes: usize) -> String {
    let mut b = vec![0u8; bytes];
    rand::rng().fill_bytes(&mut b);
    base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, b)
}

#[allow(clippy::type_complexity)]
async fn from_session(app: &App, sid: &str) -> Result<Option<Principal>, AuthError> {
    let row: Option<(String, Option<String>, Option<String>, Vec<String>, String, DateTime<Utc>)> = sqlx::query_as(
        "SELECT subject, name, email, roles, csrf, auth_time FROM web_sessions WHERE id_hash = $1 AND expires_at > now()",
    )
    .bind(hash(sid))
    .fetch_optional(&app.pool)
    .await
    .map_err(|e| AuthError::Internal(e.to_string()))?;
    Ok(row.map(|(subject, name, email, roles, csrf, auth_time)| Principal::User { subject, name, email, roles, csrf, auth_time }))
}

/// Resolve the request's principal, if any.
pub async fn resolve(app: &App, parts: &Parts) -> Result<Option<Principal>, AuthError> {
    if let Some(h) = parts.headers.get(axum::http::header::AUTHORIZATION).and_then(|v| v.to_str().ok())
        && let Some(tok) = h.strip_prefix("Bearer ").map(str::trim)
    {
        if tok.starts_with("fm_") {
            return match foreman_store::authenticate_token(&app.pool, tok).await.map_err(|e| AuthError::Internal(e.to_string()))? {
                Some(t) => Ok(Some(Principal::Token { id: t.id.to_string(), name: t.name, scopes: t.scopes })),
                None => Err(AuthError::Unauthenticated),
            };
        }
        return match app.machine.validate(app, tok).await {
            Some(p) => Ok(Some(p)),
            None => Err(AuthError::Unauthenticated),
        };
    }
    if app.dev_login {
        return Ok(Some(Principal::User {
            subject: "dev".into(),
            name: Some("dev".into()),
            email: None,
            roles: vec!["admin".into()],
            csrf: "dev".into(),
            auth_time: Utc::now(),
        }));
    }
    let jar = CookieJar::from_headers(&parts.headers);
    if let Some(c) = jar.get(SESSION_COOKIE) {
        return from_session(app, c.value()).await;
    }
    Ok(None)
}

impl FromRequestParts<App> for Principal {
    type Rejection = AuthError;
    async fn from_request_parts(parts: &mut Parts, app: &App) -> Result<Self, Self::Rejection> {
        if let Some(p) = parts.extensions.get::<Principal>() {
            return Ok(p.clone());
        }
        resolve(app, parts).await?.ok_or(AuthError::Unauthenticated)
    }
}

impl OptionalFromRequestParts<App> for Principal {
    type Rejection = AuthError;
    async fn from_request_parts(parts: &mut Parts, app: &App) -> Result<Option<Self>, Self::Rejection> {
        match resolve(app, parts).await {
            Ok(p) => Ok(p),
            Err(AuthError::Unauthenticated) => Ok(None),
            Err(e) => Err(e),
        }
    }
}

/// Validates Authentik-issued JWT access tokens (client_credentials) against
/// the issuer's JWKS. Keys are cached and refreshed on an unknown `kid`.
#[derive(Default)]
pub struct MachineAuth {
    /// jwks_uri -> (keys, fetched at)
    jwks: RwLock<std::collections::HashMap<String, (jsonwebtoken::jwk::JwkSet, std::time::Instant)>>,
}

fn unverified_claims(token: &str) -> Option<serde_json::Value> {
    let payload = token.split('.').nth(1)?;
    let bytes = base64::Engine::decode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, payload.trim_end_matches('=')).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn claim_str(claims: &serde_json::Value, k: &str) -> Option<String> {
    match claims.get(k)? {
        serde_json::Value::String(s) => Some(s.clone()),
        serde_json::Value::Null => None,
        other => Some(other.to_string()),
    }
}

impl MachineAuth {
    async fn keys(&self, app: &App, jwks_uri: &str, refresh: bool) -> Option<jsonwebtoken::jwk::JwkSet> {
        if !refresh
            && let Some((k, at)) = self.jwks.read().await.get(jwks_uri)
            && at.elapsed() < std::time::Duration::from_secs(3600)
        {
            return Some(k.clone());
        }
        let set: jsonwebtoken::jwk::JwkSet = app.http.get(jwks_uri).send().await.ok()?.error_for_status().ok()?.json().await.ok()?;
        self.jwks.write().await.insert(jwks_uri.to_owned(), (set.clone(), std::time::Instant::now()));
        Some(set)
    }

    /// Verify a JWT's signature against `jwks_uri` (refetching once on an
    /// unknown kid) and its iss/aud/exp.
    async fn verify(&self, app: &App, token: &str, jwks_uri: &str, issuer: &str, audience: &str) -> Option<serde_json::Value> {
        let header = jsonwebtoken::decode_header(token).ok()?;
        let kid = header.kid.clone()?;
        let mut set = self.keys(app, jwks_uri, false).await?;
        if set.find(&kid).is_none() {
            set = self.keys(app, jwks_uri, true).await?;
        }
        let key = jsonwebtoken::DecodingKey::from_jwk(set.find(&kid)?).ok()?;
        let mut v = jsonwebtoken::Validation::new(header.alg);
        v.set_issuer(&[issuer, issuer.trim_end_matches('/')]);
        v.set_audience(&[audience]);
        Some(jsonwebtoken::decode::<serde_json::Value>(token, &key, &v).ok()?.claims)
    }

    pub async fn validate(&self, app: &App, token: &str) -> Option<Principal> {
        // A configured external issuer (e.g. Forgejo Actions) first: picked by
        // the token's (unverified) iss, then fully verified.
        let iss = unverified_claims(token).and_then(|c| claim_str(&c, "iss"))?;
        if let Some(t) = app.config.trusted_issuers.iter().find(|t| t.issuer.trim_end_matches('/') == iss.trim_end_matches('/')) {
            return self.validate_trusted(app, token, t).await;
        }
        let oidc = app.config.oidc.as_ref()?;
        let disco = app.oidc_discovery().await.ok()?;
        let claims = self.verify(app, token, &disco.jwks_uri, &oidc.issuer, &oidc.client_id).await?;
        let roles = crate::oidc::roles_from_claims(oidc, &claims);
        if roles.is_empty() {
            return None;
        }
        let subject = claims.get("sub").and_then(|s| s.as_str()).unwrap_or("?").to_owned();
        Some(Principal::Machine { subject, roles })
    }

    async fn validate_trusted(&self, app: &App, token: &str, t: &foreman_worker::config::TrustedIssuer) -> Option<Principal> {
        let url = format!("{}/.well-known/openid-configuration", t.issuer.trim_end_matches('/'));
        let disco: serde_json::Value = app.http.get(&url).send().await.ok()?.error_for_status().ok()?.json().await.ok()?;
        let jwks_uri = disco.get("jwks_uri")?.as_str()?.to_owned();
        let claims = self.verify(app, token, &jwks_uri, &t.issuer, &t.audience).await?;
        for (k, m) in &t.claims {
            match claim_str(&claims, k) {
                Some(v) if m.matches(&v) => {}
                other => {
                    tracing::warn!(issuer = %t.name, claim = %k, value = ?other, "trusted-issuer token rejected by a claim rule");
                    return None;
                }
            }
        }
        let sub = claim_str(&claims, "sub").unwrap_or_default();
        Some(Principal::Token { id: format!("oidc:{}:{sub}", t.name), name: format!("oidc:{}", t.name), scopes: t.scopes.clone() })
    }
}

pub type SharedMachineAuth = Arc<MachineAuth>;
