//! API tokens: `fm_<43 chars base64url>`, stored as SHA-256. Scopes are
//! `<resource>:<pattern>:<action>`-style strings matched with `*` globs.

use chrono::{DateTime, Utc};
use rand::RngCore;
use serde::Serialize;
use sha2::{Digest, Sha256};
use sqlx::{FromRow, PgPool};
use uuid::Uuid;

use crate::StoreError;

#[derive(Debug, Clone, FromRow, Serialize)]
pub struct TokenRow {
    pub id: Uuid,
    pub name: String,
    pub scopes: Vec<String>,
    pub created_by: String,
    pub created_at: DateTime<Utc>,
    pub expires_at: Option<DateTime<Utc>>,
    pub last_used_at: Option<DateTime<Utc>>,
    pub revoked_at: Option<DateTime<Utc>>,
}

fn hash(secret: &str) -> Vec<u8> {
    Sha256::digest(secret.as_bytes()).to_vec()
}

/// Create a token; the plaintext is returned once and never stored.
pub async fn create_token(
    pool: &PgPool,
    name: &str,
    scopes: &[String],
    created_by: &str,
    expires_at: Option<DateTime<Utc>>,
) -> Result<(Uuid, String), StoreError> {
    let mut raw = [0u8; 32];
    rand::rng().fill_bytes(&mut raw);
    let secret = format!("fm_{}", hex::encode(raw));
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO api_tokens (name, hash, scopes, created_by, expires_at) VALUES ($1, $2, $3, $4, $5) RETURNING id",
    )
    .bind(name)
    .bind(hash(&secret))
    .bind(scopes)
    .bind(created_by)
    .bind(expires_at)
    .fetch_one(pool)
    .await?;
    Ok((id, secret))
}

/// Look up a live token by its plaintext and record the use.
pub async fn authenticate_token(pool: &PgPool, secret: &str) -> Result<Option<TokenRow>, StoreError> {
    Ok(sqlx::query_as::<_, TokenRow>(
        "UPDATE api_tokens SET last_used_at = now()
         WHERE hash = $1 AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at > now())
         RETURNING id, name, scopes, created_by, created_at, expires_at, last_used_at, revoked_at",
    )
    .bind(hash(secret))
    .fetch_optional(pool)
    .await?)
}

pub async fn list_tokens(pool: &PgPool) -> Result<Vec<TokenRow>, StoreError> {
    Ok(sqlx::query_as::<_, TokenRow>(
        "SELECT id, name, scopes, created_by, created_at, expires_at, last_used_at, revoked_at FROM api_tokens ORDER BY created_at DESC",
    )
    .fetch_all(pool)
    .await?)
}

pub async fn revoke_token(pool: &PgPool, id: Uuid) -> Result<bool, StoreError> {
    Ok(sqlx::query("UPDATE api_tokens SET revoked_at = now() WHERE id = $1 AND revoked_at IS NULL")
        .bind(id)
        .execute(pool)
        .await?
        .rows_affected()
        == 1)
}

/// `*` matches any run of characters within one `:`-separated segment;
/// a lone `*` scope or `admin` grants everything.
pub fn scope_allows(granted: &[String], needed: &str) -> bool {
    granted.iter().any(|g| g == "admin" || g == "*" || glob_match(g, needed))
}

fn glob_match(pattern: &str, s: &str) -> bool {
    let (p, t): (Vec<&str>, Vec<&str>) = (pattern.split(':').collect(), s.split(':').collect());
    p.len() == t.len() && p.iter().zip(&t).all(|(p, t)| segment_match(p, t))
}

fn segment_match(p: &str, t: &str) -> bool {
    match p.split_once('*') {
        None => p == t,
        Some((pre, rest)) => {
            let Some(t) = t.strip_prefix(pre) else { return false };
            if rest.is_empty() {
                return true;
            }
            (0..=t.len()).any(|i| t.is_char_boundary(i) && segment_match(rest, &t[i..]))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scopes() {
        let g = vec!["workflow:flake-*:trigger".to_string(), "run:*:read".to_string()];
        assert!(scope_allows(&g, "workflow:flake-bump-fix:trigger"));
        assert!(!scope_allows(&g, "workflow:hello:trigger"));
        assert!(!scope_allows(&g, "workflow:flake-bump-fix:register"));
        assert!(scope_allows(&g, "run:any:read"));
        assert!(scope_allows(&["admin".into()], "anything:at:all"));
        assert!(!scope_allows(&["workflow:*:trigger".into()], "workflow:a:b:trigger"));
    }
}
