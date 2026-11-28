//! The foreman server: JSON API, web UI, OIDC login and MCP endpoints.
//! `main.rs` wires it to the CLI; tests build it directly.

pub mod api;
pub mod app;
pub mod auth;
pub mod mcp;
pub mod oidc;
pub mod ui;

use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::get;

pub fn router(app: &app::App) -> Router {
    Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/readyz", get(readyz))
        .route("/.well-known/openid-configuration", get(discovery))
        .route("/.well-known/jwks.json", get(jwks))
        .route("/auth/login", get(oidc::login))
        .route("/auth/callback", get(oidc::callback))
        .route("/auth/logout", get(oidc::logout))
        .merge(api::router())
        .merge(ui::router())
        .merge(mcp::router(app))
        .with_state(app.clone())
}

/// foreman as a JWT issuer (Forgejo Authorized Integrations). 404 when no
/// issuer is configured.
async fn discovery(State(app): State<app::App>) -> Result<axum::Json<serde_json::Value>, StatusCode> {
    app.issuer().map(|i| axum::Json(i.discovery())).ok_or(StatusCode::NOT_FOUND)
}

async fn jwks(State(app): State<app::App>) -> Result<axum::Json<serde_json::Value>, StatusCode> {
    app.issuer().map(|i| axum::Json(i.jwks())).ok_or(StatusCode::NOT_FOUND)
}

async fn readyz(State(app): State<app::App>) -> (StatusCode, &'static str) {
    match foreman_store::ready(&app.pool).await {
        Ok(true) => (StatusCode::OK, "ready"),
        Ok(false) => (StatusCode::SERVICE_UNAVAILABLE, "migrations pending"),
        Err(e) => {
            tracing::warn!(error = %e, "readiness check failed");
            (StatusCode::SERVICE_UNAVAILABLE, "database unavailable")
        }
    }
}
