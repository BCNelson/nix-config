//! Embeddings through Ollama, and the background worker that fills them in.
//!
//! Writes never wait for an embedding: a changed card is written with
//! `embedding = NULL` and a NOTIFY, and this worker picks it up. If Ollama is
//! down, keyword search keeps working and the queue drains when it is back.

use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use sqlx::{PgPool, Row};

#[derive(Clone)]
pub struct Embedder {
    http: reqwest::Client,
    pub url: String,
    pub model: String,
    pub dims: usize,
    pub doc_prefix: String,
    pub query_prefix: String,
}

impl Embedder {
    pub fn new(url: String, model: String, dims: usize, doc_prefix: String, query_prefix: String) -> Self {
        let http = reqwest::Client::builder().timeout(Duration::from_secs(60)).build().expect("reqwest client");
        Self { http, url: url.trim_end_matches('/').to_owned(), model, dims, doc_prefix, query_prefix }
    }

    pub async fn embed(&self, texts: &[String]) -> Result<Vec<Vec<f32>>> {
        let resp = self
            .http
            .post(format!("{}/api/embed", self.url))
            .json(&json!({ "model": self.model, "input": texts }))
            .send()
            .await
            .context("ollama unreachable")?;
        let status = resp.status();
        let body: Value = resp.json().await.context("ollama: bad response")?;
        if !status.is_success() {
            bail!("ollama {status}: {}", body.get("error").and_then(Value::as_str).unwrap_or("?"));
        }
        let out: Vec<Vec<f32>> = serde_json::from_value(body.get("embeddings").cloned().unwrap_or(Value::Null)).context("ollama: no embeddings")?;
        if out.len() != texts.len() {
            bail!("ollama returned {} embeddings for {} inputs", out.len(), texts.len());
        }
        if let Some(v) = out.first()
            && v.len() != self.dims
        {
            bail!("{} returns {} dimensions, the index is vector({}); a model change needs a migration", self.model, v.len(), self.dims);
        }
        Ok(out)
    }

    pub async fn query(&self, text: &str) -> Result<Vec<f32>> {
        Ok(self.embed(&[format!("{}{text}", self.query_prefix)]).await?.remove(0))
    }
}

/// pgvector's text form: "[0.1,0.2,...]" (cast with ::vector).
pub fn vec_literal(v: &[f32]) -> String {
    let mut s = String::with_capacity(v.len() * 10);
    s.push('[');
    for (i, x) in v.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push_str(&x.to_string());
    }
    s.push(']');
    s
}

/// One pass: embed up to `batch` pending docs. Returns how many were done.
pub async fn embed_pending(pool: &PgPool, emb: &Embedder, batch: i64) -> Result<usize> {
    let mut tx = pool.begin().await?;
    // attempts caps retries for a card Ollama keeps rejecting; a model change
    // (or a manual UPDATE docs SET attempts = 0) puts it back in the queue.
    let rows = sqlx::query(
        "SELECT owner_kind, owner_id, text FROM docs
          WHERE embedding IS NULL AND attempts < 5
          ORDER BY updated_at LIMIT $1 FOR UPDATE SKIP LOCKED",
    )
    .bind(batch)
    .fetch_all(&mut *tx)
    .await?;
    if rows.is_empty() {
        return Ok(0);
    }
    let texts: Vec<String> = rows.iter().map(|r| format!("{}{}", emb.doc_prefix, r.get::<String, _>("text"))).collect();
    match emb.embed(&texts).await {
        Ok(vecs) => {
            for (r, v) in rows.iter().zip(vecs) {
                sqlx::query("UPDATE docs SET embedding = $3::vector, model = $4 WHERE owner_kind = $1 AND owner_id = $2")
                    .bind(r.get::<String, _>("owner_kind"))
                    .bind(r.get::<uuid::Uuid, _>("owner_id"))
                    .bind(vec_literal(&v))
                    .bind(&emb.model)
                    .execute(&mut *tx)
                    .await?;
            }
            tx.commit().await?;
            Ok(rows.len())
        }
        Err(e) => {
            for r in &rows {
                sqlx::query("UPDATE docs SET attempts = attempts + 1 WHERE owner_kind = $1 AND owner_id = $2")
                    .bind(r.get::<String, _>("owner_kind"))
                    .bind(r.get::<uuid::Uuid, _>("owner_id"))
                    .execute(&mut *tx)
                    .await?;
            }
            tx.commit().await?;
            Err(e)
        }
    }
}

pub async fn worker(pool: PgPool, emb: Embedder) {
    // Docs written by an older model get re-embedded.
    if let Err(e) = sqlx::query("UPDATE docs SET embedding = NULL, attempts = 0 WHERE model IS DISTINCT FROM $1 AND embedding IS NOT NULL")
        .bind(&emb.model)
        .execute(&pool)
        .await
    {
        tracing::warn!("embed worker: resetting stale embeddings failed: {e:#}");
    }
    let mut listener = match sqlx::postgres::PgListener::connect_with(&pool).await {
        Ok(mut l) => {
            if let Err(e) = l.listen("almanac_embed").await {
                tracing::warn!("embed worker: LISTEN failed, polling only: {e:#}");
            }
            Some(l)
        }
        Err(e) => {
            tracing::warn!("embed worker: no listener, polling only: {e:#}");
            None
        }
    };
    let mut backoff = Duration::from_secs(1);
    loop {
        match embed_pending(&pool, &emb, 32).await {
            Ok(n) if n > 0 => {
                tracing::debug!("embedded {n} docs");
                backoff = Duration::from_secs(1);
                continue;
            }
            Ok(_) => backoff = Duration::from_secs(1),
            Err(e) => {
                tracing::warn!("embedding failed (retrying in {backoff:?}): {e:#}");
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(300));
                continue;
            }
        }
        // Wait for a NOTIFY, or poll every 30s in case one was missed.
        match listener.as_mut() {
            Some(l) => {
                let _ = tokio::time::timeout(Duration::from_secs(30), l.recv()).await;
            }
            None => tokio::time::sleep(Duration::from_secs(30)).await,
        }
    }
}
