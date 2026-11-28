//! Shared server state.

use std::sync::Arc;

use foreman_engine::EngineConfig;
use foreman_worker::Config;
use serde::Deserialize;
use sqlx::PgPool;
use tokio::sync::RwLock;

use crate::auth::{MachineAuth, SharedMachineAuth};

#[derive(Clone)]
pub struct App {
    pub pool: PgPool,
    pub config: Arc<Config>,
    #[allow(dead_code)]
    pub engine: EngineConfig,
    pub base_url: String,
    pub http: reqwest::Client,
    /// Test/bootstrap only: every browser request is an admin. Never set in
    /// production (the NixOS module has no option for it).
    pub dev_login: bool,
    pub machine: SharedMachineAuth,
    discovery: Arc<RwLock<Option<Discovery>>>,
    issuer_enabled: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Discovery {
    pub issuer: String,
    pub authorization_endpoint: String,
    pub token_endpoint: String,
    pub jwks_uri: String,
}

impl App {
    pub fn new(pool: PgPool, config: Config, engine: EngineConfig, dev_login: bool) -> Self {
        let base_url = config.base_url.clone().unwrap_or_else(|| engine.base_url.clone());
        Self {
            pool,
            engine,
            base_url: base_url.trim_end_matches('/').to_owned(),
            http: reqwest::Client::builder()
                .user_agent(concat!("foreman/", env!("CARGO_PKG_VERSION")))
                .timeout(std::time::Duration::from_secs(20))
                .build()
                .expect("http client"),
            dev_login,
            machine: Arc::new(MachineAuth::default()),
            discovery: Arc::default(),
            // The server is the one process that creates the signing key
            // (workers only read it), and it does so at start.
            issuer_enabled: config.issuer.as_ref().is_some_and(|c| match foreman_worker::issuer::Issuer::load(c, &base_url) {
                Ok(_) => true,
                Err(e) => {
                    tracing::error!(error = %e, "JWT issuer disabled");
                    false
                }
            }),
            config: Arc::new(config),
        }
    }

    /// The issuer as the key file says now (so a replaced key shows up in
    /// the JWKS without a restart).
    pub fn issuer(&self) -> Option<foreman_worker::issuer::Issuer> {
        if !self.issuer_enabled {
            return None;
        }
        let cfg = self.config.issuer.as_ref()?;
        foreman_worker::issuer::Issuer::load(cfg, &self.base_url)
            .inspect_err(|e| tracing::error!(error = %e, "loading the issuer key failed"))
            .ok()
    }

    pub fn secure_cookies(&self) -> bool {
        self.base_url.starts_with("https://")
    }

    pub async fn oidc_discovery(&self) -> Result<Discovery, String> {
        if let Some(d) = &*self.discovery.read().await {
            return Ok(d.clone());
        }
        let oidc = self.config.oidc.as_ref().ok_or("OIDC is not configured")?;
        let url = format!("{}/.well-known/openid-configuration", oidc.issuer.trim_end_matches('/'));
        let d: Discovery = self
            .http
            .get(&url)
            .send()
            .await
            .and_then(reqwest::Response::error_for_status)
            .map_err(|e| format!("OIDC discovery {url}: {e}"))?
            .json()
            .await
            .map_err(|e| format!("OIDC discovery {url}: {e}"))?;
        *self.discovery.write().await = Some(d.clone());
        Ok(d)
    }
}
