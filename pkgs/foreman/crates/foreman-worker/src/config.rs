//! Worker configuration: one JSON file (`FOREMAN_CONFIG`), written by the
//! NixOS module. Secrets are never in it: connections name files (systemd
//! credentials) that are read when a step needs them.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::Deserialize;

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub struct Config {
    /// Public URL of the foreman server (links, agent MCP endpoint).
    pub base_url: Option<String>,
    pub connections: BTreeMap<String, Connection>,
    pub environments: BTreeMap<String, Environment>,
    /// Webhook HMAC secrets per workflow (`/hooks/<workflow>`).
    pub webhooks: BTreeMap<String, Webhook>,
    pub notify: Option<NotifyConfig>,
    pub oidc: Option<Oidc>,
    /// foreman as a JWT issuer (Forgejo Authorized Integrations).
    pub issuer: Option<crate::issuer::IssuerConfig>,
    /// Other issuers whose JWTs foreman accepts as bearer tokens (e.g.
    /// Forgejo Actions' OIDC tokens), mapped to fixed scopes.
    pub trusted_issuers: Vec<TrustedIssuer>,
    pub worker: WorkerSettings,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Connection {
    /// forgejo | github | ntfy | http | anthropic | openai | gemini | ollama | openrouter | openai_compat
    pub kind: String,
    pub url: Option<String>,
    /// File holding the secret (token / API key). Relative paths resolve
    /// against `$CREDENTIALS_DIRECTORY`.
    pub token_file: Option<PathBuf>,
    /// For agents: which env var the secret is exported as (e.g.
    /// `CLAUDE_CODE_OAUTH_TOKEN` for subscription mode).
    pub env: Option<String>,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    /// Forge connections: authenticate with a short-lived JWT foreman signs
    /// for this audience (the value Forgejo shows for the Authorized
    /// Integration) instead of a stored token.
    pub audience: Option<String>,
    /// Codex through this connection's url: the provider's `wire_api`
    /// (`responses`, the default, or `chat` for chat-completions-only
    /// endpoints).
    pub wire_api: Option<String>,
}

impl Connection {
    pub fn secret(&self) -> std::io::Result<Option<String>> {
        let Some(f) = &self.token_file else { return Ok(None) };
        let path = resolve_credential(f);
        Ok(Some(std::fs::read_to_string(path)?.trim().to_owned()))
    }
}

pub fn resolve_credential(f: &Path) -> PathBuf {
    if f.is_absolute() {
        return f.to_owned();
    }
    match std::env::var_os("CREDENTIALS_DIRECTORY") {
        Some(dir) => Path::new(&dir).join(f),
        None => f.to_owned(),
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Environment {
    /// `local`: a process on the worker host (PATH from `path`), confined by
    /// the worker's own systemd sandbox. `podman`: a rootless container.
    pub backend: Backend,
    /// podman: image reference, e.g. `localhost/foreman-env-base:latest`.
    pub image: Option<String>,
    /// podman: a `docker load`-able archive (Nix dockerTools) loaded if the
    /// image is missing.
    pub image_archive: Option<PathBuf>,
    /// local: directories prepended to PATH (a Nix buildEnv's bin).
    #[serde(default)]
    pub path: Vec<PathBuf>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    /// podman `--network`: none | slirp4netns | pasta | host
    pub network: Option<String>,
    pub memory: Option<String>,
    pub cpus: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Backend {
    Local,
    Podman,
}

/// An external OIDC issuer foreman trusts: a JWT it signed (checked against
/// its JWKS), for `audience`, whose claims match every rule, authenticates as
/// `oidc:<name>` with exactly `scopes`.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TrustedIssuer {
    pub name: String,
    /// The `iss` claim; discovery is `<issuer>/.well-known/openid-configuration`.
    pub issuer: String,
    pub audience: String,
    /// claim -> required value, or a list of allowed values; `*` globs.
    #[serde(default)]
    pub claims: BTreeMap<String, ClaimMatch>,
    pub scopes: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum ClaimMatch {
    One(String),
    Any(Vec<String>),
}

impl ClaimMatch {
    pub fn matches(&self, value: &str) -> bool {
        let one = |p: &str| glob(p, value);
        match self {
            Self::One(p) => one(p),
            Self::Any(ps) => ps.iter().any(|p| one(p)),
        }
    }
}

/// `*` matches any run of characters.
fn glob(pattern: &str, s: &str) -> bool {
    match pattern.split_once('*') {
        None => pattern == s,
        Some((pre, rest)) => {
            let Some(t) = s.strip_prefix(pre) else { return false };
            rest.is_empty() || (0..=t.len()).any(|i| t.is_char_boundary(i) && glob(rest, &t[i..]))
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Webhook {
    /// hmac_forgejo | hmac_github | bearer
    pub kind: String,
    pub secret_file: PathBuf,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NotifyConfig {
    /// Connection name of kind ntfy for engine notifications.
    pub ntfy: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Oidc {
    pub issuer: String,
    pub client_id: String,
    pub client_secret_file: PathBuf,
    #[serde(default = "default_groups_claim")]
    pub groups_claim: String,
    pub admin_group: String,
    pub operator_group: String,
    pub viewer_group: Option<String>,
}

fn default_groups_claim() -> String {
    "groups".into()
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct WorkerSettings {
    pub tags: Vec<String>,
    pub slots: usize,
    pub workspaces_dir: PathBuf,
    pub default_environment: String,
    pub podman: PathBuf,
    /// Keep a finished run's workspace this long (for debugging).
    pub keep_workspaces: String,
}

impl Default for WorkerSettings {
    fn default() -> Self {
        Self {
            tags: vec!["default".into()],
            slots: 4,
            workspaces_dir: PathBuf::from("/var/lib/foreman/workspaces"),
            default_environment: "local".into(),
            podman: PathBuf::from("podman"),
            keep_workspaces: "1d".into(),
        }
    }
}

impl Config {
    pub fn load(path: Option<&Path>) -> Result<Self, String> {
        let Some(path) = path else { return Ok(Self::default()) };
        let s = std::fs::read_to_string(path).map_err(|e| format!("reading {}: {e}", path.display()))?;
        serde_json::from_str(&s).map_err(|e| format!("parsing {}: {e}", path.display()))
    }

    pub fn connection(&self, name: &str) -> Result<&Connection, String> {
        self.connections.get(name).ok_or_else(|| format!("unknown connection `{name}`"))
    }

    /// The first connection of a kind (when a step doesn't name one).
    pub fn connection_of_kind(&self, kind: &str) -> Option<(&str, &Connection)> {
        self.connections.iter().find(|(_, c)| c.kind == kind).map(|(n, c)| (n.as_str(), c))
    }

    /// `local` always exists, even when not configured.
    pub fn environment(&self, name: &str) -> Result<Environment, String> {
        match self.environments.get(name) {
            Some(e) => Ok(e.clone()),
            None if name == "local" => Ok(Environment {
                backend: Backend::Local,
                image: None,
                image_archive: None,
                path: vec![],
                env: BTreeMap::new(),
                network: None,
                memory: None,
                cpus: None,
            }),
            None => Err(format!("unknown environment `{name}`")),
        }
    }
}
