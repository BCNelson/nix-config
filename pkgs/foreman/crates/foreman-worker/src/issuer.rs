//! foreman as an OIDC-style JWT issuer, for Forgejo "Authorized Integrations"
//! (Generic JWT): Forgejo fetches `<base>/.well-known/openid-configuration`
//! and its `jwks_uri`, then trusts JWTs foreman signs, so no forge token or
//! password is stored anywhere.
//!
//! The RS256 key is generated on first use and kept in a 0600 file under
//! foreman's state directory (not in the database, so not in backups). If it
//! is lost a new one is generated and Forgejo picks it up from the JWKS.

use std::path::{Path, PathBuf};
use std::time::Duration;

use base64::Engine;
use jsonwebtoken::{Algorithm, EncodingKey, Header};
use rsa::pkcs8::{DecodePrivateKey, EncodePrivateKey, LineEnding};
use rsa::traits::PublicKeyParts;
use serde::Deserialize;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct IssuerConfig {
    pub key_file: PathBuf,
    /// Lifetime of minted tokens, e.g. `10m`.
    #[serde(default = "default_ttl")]
    pub ttl: String,
}

fn default_ttl() -> String {
    "10m".into()
}

pub struct Issuer {
    iss: String,
    kid: String,
    key: EncodingKey,
    jwk: Value,
    ttl: Duration,
}

fn b64(b: &[u8]) -> String {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(b)
}

/// Create the key file if it does not exist yet (atomically: write a temp
/// file, then hard-link it into place, which fails if another process won).
fn load_or_create_pem(path: &Path) -> Result<String, String> {
    if let Ok(pem) = std::fs::read_to_string(path) {
        return Ok(pem);
    }
    let dir = path.parent().ok_or("issuer key_file has no parent directory")?;
    std::fs::create_dir_all(dir).map_err(|e| format!("creating {}: {e}", dir.display()))?;
    let key = <rsa::PrivateKey as rsa::Generate>::generate();
    let pem = key.to_pkcs8_pem(LineEnding::LF).map_err(|e| e.to_string())?;
    let tmp = dir.join(format!(".signing-key.{}.tmp", std::process::id()));
    {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(|e| format!("writing {}: {e}", tmp.display()))?;
        f.write_all(pem.as_bytes()).map_err(|e| e.to_string())?;
    }
    let linked = std::fs::hard_link(&tmp, path);
    let _ = std::fs::remove_file(&tmp);
    match linked {
        Ok(()) => {
            tracing::info!(key = %path.display(), "generated a new issuer signing key");
            Ok(pem.to_string())
        }
        // Someone else created it first: use theirs.
        Err(_) => std::fs::read_to_string(path).map_err(|e| format!("reading {}: {e}", path.display())),
    }
}

impl Issuer {
    /// Load the key, creating it if `create` (the server does, at start;
    /// workers only read it, so exactly one process ever writes the key).
    pub fn load(cfg: &IssuerConfig, base_url: &str) -> Result<Self, String> {
        Self::load_with(cfg, base_url, true)
    }

    pub fn load_existing(cfg: &IssuerConfig, base_url: &str) -> Result<Self, String> {
        Self::load_with(cfg, base_url, false)
    }

    fn load_with(cfg: &IssuerConfig, base_url: &str, create: bool) -> Result<Self, String> {
        let pem = if create {
            load_or_create_pem(&cfg.key_file)?
        } else {
            std::fs::read_to_string(&cfg.key_file)
                .map_err(|e| format!("issuer key {} not readable yet (the server creates it): {e}", cfg.key_file.display()))?
        };
        let private = rsa::PrivateKey::from_pkcs8_pem(&pem).map_err(|e| format!("issuer key: {e}"))?;
        let (n, e) = (private.n_bytes(), private.e_bytes());
        let kid = hex::encode(&Sha256::digest(&n)[..8]);
        let jwk = json!({ "kty": "RSA", "use": "sig", "alg": "RS256", "kid": kid, "n": b64(&n), "e": b64(&e) });
        // jsonwebtoken (without its PEM feature) takes PKCS#1 DER.
        let der = rsa::pkcs1::EncodeRsaPrivateKey::to_pkcs1_der(&private).map_err(|e| format!("issuer key: {e}"))?;
        let key = EncodingKey::from_rsa_der(der.as_bytes());
        let ttl = humantime::parse_duration(&cfg.ttl).map_err(|e| format!("issuer ttl: {e}"))?;
        Ok(Self { iss: base_url.trim_end_matches('/').to_owned(), kid, key, jwk, ttl })
    }

    pub fn issuer(&self) -> &str {
        &self.iss
    }

    pub fn jwks(&self) -> Value {
        json!({ "keys": [self.jwk] })
    }

    pub fn discovery(&self) -> Value {
        json!({
            "issuer": self.iss,
            "jwks_uri": format!("{}/.well-known/jwks.json", self.iss),
            "id_token_signing_alg_values_supported": ["RS256"],
            "response_types_supported": ["id_token"],
            "subject_types_supported": ["public"],
            "claims_supported": ["iss", "aud", "sub", "exp", "iat", "nbf", "jti", "workflow", "run_id", "step_id", "attempt", "triggered_by", "repository"],
        })
    }

    /// Sign a token for `aud` with the standard claims plus `extra`.
    pub fn mint(&self, aud: &str, sub: &str, extra: Map<String, Value>) -> Result<String, String> {
        let now = chrono::Utc::now().timestamp();
        let mut claims = extra;
        claims.insert("iss".into(), json!(self.iss));
        claims.insert("aud".into(), json!(aud));
        claims.insert("sub".into(), json!(sub));
        claims.insert("iat".into(), json!(now));
        claims.insert("nbf".into(), json!(now - 30));
        claims.insert("exp".into(), json!(now + self.ttl.as_secs() as i64));
        claims.insert("jti".into(), json!(uuid::Uuid::new_v4().to_string()));
        let mut header = Header::new(Algorithm::RS256);
        header.kid = Some(self.kid.clone());
        jsonwebtoken::encode(&header, &Value::Object(claims), &self.key).map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn minted_tokens_verify_against_the_jwks() {
        let dir = tempfile::tempdir().unwrap();
        let cfg = IssuerConfig { key_file: dir.path().join("k/signing-key.pem"), ttl: "5m".into() };
        let issuer = Issuer::load(&cfg, "https://foreman.example/").unwrap();
        assert_eq!(issuer.issuer(), "https://foreman.example");
        let mut extra = Map::new();
        extra.insert("workflow".into(), json!("flake-bump-fix"));
        let token = issuer.mint("aud-123", "foreman:flake-bump-fix:r1", extra).unwrap();

        let jwks: jsonwebtoken::jwk::JwkSet = serde_json::from_value(issuer.jwks()).unwrap();
        let header = jsonwebtoken::decode_header(&token).unwrap();
        let jwk = jwks.find(header.kid.as_deref().unwrap()).unwrap();
        let mut v = jsonwebtoken::Validation::new(Algorithm::RS256);
        v.set_audience(&["aud-123"]);
        v.set_issuer(&["https://foreman.example"]);
        let data = jsonwebtoken::decode::<Value>(&token, &jsonwebtoken::DecodingKey::from_jwk(jwk).unwrap(), &v).unwrap();
        assert_eq!(data.claims["workflow"], "flake-bump-fix");
        assert!(data.claims["exp"].as_i64().unwrap() - data.claims["iat"].as_i64().unwrap() == 300);

        // The key persists (same kid on reload) and the file is private.
        let again = Issuer::load(&cfg, "https://foreman.example").unwrap();
        assert_eq!(again.jwks(), issuer.jwks());
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&cfg.key_file).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(issuer.discovery()["jwks_uri"].as_str().unwrap().starts_with("https://foreman.example/.well-known/"));
    }
}
