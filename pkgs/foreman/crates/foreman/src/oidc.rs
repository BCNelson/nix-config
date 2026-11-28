//! OIDC login (authorization code + PKCE) against Authentik.
//!
//! The ID token arrives over the direct TLS back-channel from the token
//! endpoint, so (per OIDC Core 3.1.3.7) TLS authenticates the issuer and the
//! signature check is not needed; iss, aud, exp and nonce are still checked.
//! Machine JWTs presented as bearer tokens *are* signature-checked (auth.rs).

use axum::extract::{Query, State};
use axum::response::{IntoResponse, Redirect, Response};
use axum_extra::extract::CookieJar;
use axum_extra::extract::cookie::{Cookie, SameSite};
use base64::Engine;
use chrono::{Duration, Utc};
use foreman_worker::config::{Oidc, resolve_credential};
use serde::Deserialize;
use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::app::App;
use crate::auth::{SESSION_COOKIE, hash, random_token};

const SESSION_DAYS: i64 = 7;

/// Roles from the token's groups claim.
pub fn roles_from_claims(oidc: &Oidc, claims: &Value) -> Vec<String> {
    let groups: Vec<&str> = claims
        .get(&oidc.groups_claim)
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let mut roles = Vec::new();
    if groups.contains(&oidc.admin_group.as_str()) {
        roles.push("admin".to_owned());
    }
    if groups.contains(&oidc.operator_group.as_str()) {
        roles.push("operator".to_owned());
    }
    if let Some(v) = &oidc.viewer_group
        && groups.contains(&v.as_str())
    {
        roles.push("viewer".to_owned());
    }
    roles
}

fn safe_return(r: Option<&str>) -> String {
    match r {
        // Only local paths: no open redirects.
        Some(p) if p.starts_with('/') && !p.starts_with("//") => p.to_owned(),
        _ => "/".to_owned(),
    }
}

#[derive(Deserialize)]
pub struct LoginQuery {
    return_to: Option<String>,
    /// `1` forces re-authentication (step-up for approvals).
    fresh: Option<String>,
}

pub async fn login(State(app): State<App>, Query(q): Query<LoginQuery>) -> Response {
    let Some(oidc) = app.config.oidc.clone() else {
        return (axum::http::StatusCode::SERVICE_UNAVAILABLE, "OIDC is not configured").into_response();
    };
    let disco = match app.oidc_discovery().await {
        Ok(d) => d,
        Err(e) => return (axum::http::StatusCode::BAD_GATEWAY, e).into_response(),
    };
    let (state, nonce, verifier) = (random_token(24), random_token(24), random_token(48));
    let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    let r = sqlx::query("INSERT INTO oidc_logins (state, nonce, verifier, return_to) VALUES ($1, $2, $3, $4)")
        .bind(&state)
        .bind(&nonce)
        .bind(&verifier)
        .bind(safe_return(q.return_to.as_deref()))
        .execute(&app.pool)
        .await;
    if let Err(e) = r {
        return (axum::http::StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response();
    }
    let _ = sqlx::query("DELETE FROM oidc_logins WHERE created_at < now() - interval '15 minutes'").execute(&app.pool).await;
    let mut url = reqwest::Url::parse(&disco.authorization_endpoint).expect("valid authorization endpoint");
    url.query_pairs_mut()
        .append_pair("response_type", "code")
        .append_pair("client_id", &oidc.client_id)
        .append_pair("redirect_uri", &format!("{}/auth/callback", app.base_url))
        .append_pair("scope", "openid profile email")
        .append_pair("state", &state)
        .append_pair("nonce", &nonce)
        .append_pair("code_challenge", &challenge)
        .append_pair("code_challenge_method", "S256");
    if q.fresh.as_deref() == Some("1") {
        url.query_pairs_mut().append_pair("prompt", "login").append_pair("max_age", "0");
    }
    Redirect::to(url.as_str()).into_response()
}

#[derive(Deserialize)]
pub struct CallbackQuery {
    code: Option<String>,
    state: Option<String>,
    error: Option<String>,
}

fn decode_jwt_payload(jwt: &str) -> Option<Value> {
    let payload = jwt.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(payload.trim_end_matches('=')).ok()?;
    serde_json::from_slice(&bytes).ok()
}

pub async fn callback(State(app): State<App>, jar: CookieJar, Query(q): Query<CallbackQuery>) -> Response {
    match finish_login(&app, q).await {
        Ok((sid, return_to)) => {
            let cookie = Cookie::build((SESSION_COOKIE, sid))
                .http_only(true)
                .secure(app.secure_cookies())
                .same_site(SameSite::Lax)
                .path("/")
                .max_age(time::Duration::days(SESSION_DAYS));
            (jar.add(cookie), Redirect::to(&return_to)).into_response()
        }
        Err(e) => {
            tracing::warn!(error = %e, "OIDC login failed");
            (axum::http::StatusCode::FORBIDDEN, format!("login failed: {e}")).into_response()
        }
    }
}

async fn finish_login(app: &App, q: CallbackQuery) -> Result<(String, String), String> {
    if let Some(e) = q.error {
        return Err(format!("identity provider returned `{e}`"));
    }
    let (code, state) = (q.code.ok_or("missing code")?, q.state.ok_or("missing state")?);
    let oidc = app.config.oidc.as_ref().ok_or("OIDC is not configured")?;
    let (nonce, verifier, return_to): (String, String, String) =
        sqlx::query_as("DELETE FROM oidc_logins WHERE state = $1 AND created_at > now() - interval '15 minutes' RETURNING nonce, verifier, return_to")
            .bind(&state)
            .fetch_optional(&app.pool)
            .await
            .map_err(|e| e.to_string())?
            .ok_or("unknown or expired login state")?;
    let disco = app.oidc_discovery().await?;
    let secret = std::fs::read_to_string(resolve_credential(&oidc.client_secret_file)).map_err(|e| format!("reading client secret: {e}"))?;
    let resp: Value = app
        .http
        .post(&disco.token_endpoint)
        .basic_auth(&oidc.client_id, Some(secret.trim()))
        .form(&[
            ("grant_type", "authorization_code"),
            ("code", code.as_str()),
            ("redirect_uri", &format!("{}/auth/callback", app.base_url)),
            ("code_verifier", verifier.as_str()),
        ])
        .send()
        .await
        .map_err(|e| format!("token request: {e}"))?
        .json()
        .await
        .map_err(|e| format!("token response: {e}"))?;
    let id_token = resp.get("id_token").and_then(Value::as_str).ok_or_else(|| format!("no id_token in token response: {resp}"))?;
    let claims = decode_jwt_payload(id_token).ok_or("malformed id_token")?;
    let iss = claims.get("iss").and_then(Value::as_str).unwrap_or_default();
    if iss.trim_end_matches('/') != disco.issuer.trim_end_matches('/') {
        return Err(format!("issuer mismatch: {iss}"));
    }
    let aud_ok = match claims.get("aud") {
        Some(Value::String(a)) => a == &oidc.client_id,
        Some(Value::Array(a)) => a.iter().any(|v| v.as_str() == Some(oidc.client_id.as_str())),
        _ => false,
    };
    if !aud_ok {
        return Err("audience mismatch".into());
    }
    if claims.get("nonce").and_then(Value::as_str) != Some(nonce.as_str()) {
        return Err("nonce mismatch".into());
    }
    if claims.get("exp").and_then(Value::as_i64).is_none_or(|exp| exp < Utc::now().timestamp()) {
        return Err("id_token expired".into());
    }
    let roles = roles_from_claims(oidc, &claims);
    if roles.is_empty() {
        return Err("you are not in any foreman group".into());
    }
    let subject = claims.get("sub").and_then(Value::as_str).ok_or("no sub")?.to_owned();
    let name = claims.get("preferred_username").or_else(|| claims.get("name")).and_then(Value::as_str).map(str::to_owned);
    let email = claims.get("email").and_then(Value::as_str).map(str::to_owned);
    let auth_time = claims
        .get("auth_time")
        .and_then(Value::as_i64)
        .and_then(|t| chrono::DateTime::from_timestamp(t, 0))
        .unwrap_or_else(Utc::now);
    let sid = random_token(32);
    sqlx::query(
        "INSERT INTO web_sessions (id_hash, subject, name, email, roles, csrf, auth_time, expires_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
    )
    .bind(hash(&sid))
    .bind(&subject)
    .bind(&name)
    .bind(&email)
    .bind(&roles)
    .bind(random_token(24))
    .bind(auth_time)
    .bind(Utc::now() + Duration::days(SESSION_DAYS))
    .execute(&app.pool)
    .await
    .map_err(|e| e.to_string())?;
    let _ = sqlx::query("DELETE FROM web_sessions WHERE expires_at < now()").execute(&app.pool).await;
    foreman_store::audit(&app.pool, &format!("user:{}", name.as_deref().unwrap_or(&subject)), "login", None, serde_json::json!({ "roles": roles }))
        .await
        .map_err(|e| e.to_string())?;
    Ok((sid, return_to))
}

pub async fn logout(State(app): State<App>, jar: CookieJar) -> Response {
    if let Some(c) = jar.get(SESSION_COOKIE) {
        let _ = sqlx::query("DELETE FROM web_sessions WHERE id_hash = $1").bind(hash(c.value())).execute(&app.pool).await;
    }
    (jar.remove(Cookie::build(SESSION_COOKIE).path("/")), Redirect::to("/")).into_response()
}
