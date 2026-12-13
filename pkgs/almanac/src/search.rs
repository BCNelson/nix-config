//! Hybrid search (keyword + semantic, merged by reciprocal rank fusion) and
//! entity resolution.

use anyhow::Result;
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{PgPool, Row};
use uuid::Uuid;

use crate::embed::{Embedder, vec_literal};

#[derive(Debug, Default, Deserialize, schemars::JsonSchema)]
pub struct SearchQuery {
    pub text: String,
    /// hybrid (default), keyword or semantic.
    #[serde(default)]
    pub mode: Option<String>,
    /// Only hits on nodes of this type.
    #[serde(default, rename = "type")]
    pub type_: Option<String>,
    /// Only hits on nodes with this trait.
    #[serde(default, rename = "trait")]
    pub trait_: Option<String>,
    /// Default 10, max 50.
    #[serde(default)]
    pub limit: Option<i64>,
}

/// Returns (hits, degraded): degraded is set when semantic search was wanted
/// but the embedder failed, so only keyword results came back.
pub async fn search(pool: &PgPool, emb: &Embedder, q: &SearchQuery) -> Result<(Vec<Value>, Option<String>)> {
    let mode = q.mode.as_deref().unwrap_or("hybrid");
    let limit = q.limit.unwrap_or(10).clamp(1, 50);
    let mut degraded = None;
    let qvec = if mode == "keyword" {
        None
    } else {
        match emb.query(&q.text).await {
            Ok(v) => Some(vec_literal(&v)),
            Err(e) => {
                degraded = Some(format!("semantic search unavailable ({e:#}); keyword results only"));
                None
            }
        }
    };
    let use_kw = mode != "semantic" || qvec.is_none();
    // RRF with k = 60 over the top 50 of each list. websearch_to_tsquery ANDs
    // terms; the OR'd variant catches partial matches with a lower rank.
    let rows = sqlx::query(
        "WITH filt AS (
            SELECT d.owner_kind, d.owner_id, d.node_id, d.text, d.tsv, d.embedding, n.name AS node_name, n.type AS node_type
              FROM docs d JOIN nodes n ON n.id = d.node_id AND n.deleted_at IS NULL
             WHERE ($4::text IS NULL OR n.type = $4) AND ($5::text IS NULL OR n.labels @> ARRAY[$5]::text[])
               AND (d.owner_kind IN ('node', 'chunk') OR EXISTS (SELECT 1 FROM events e WHERE e.id = d.owner_id AND e.deleted_at IS NULL))
         ), tq AS (
            -- strict: every term (websearch syntax); loose: any term. The
            -- loose query is built from already-normalised lexemes, quoted,
            -- and cast (not to_tsquery'd) so they are not stemmed twice.
            SELECT websearch_to_tsquery('english', $1) AS strict,
                   NULLIF(array_to_string(ARRAY(SELECT quote_literal(l) FROM unnest(tsvector_to_array(to_tsvector('english', $1))) l), ' | '), '')::tsquery AS loose
         ), kw AS (
            SELECT owner_kind, owner_id, row_number() OVER (ORDER BY
                     coalesce(ts_rank_cd(tsv, tq.strict), 0) * 2 + coalesce(ts_rank_cd(tsv, tq.loose), 0)
                   DESC) AS r
              FROM filt, tq
             WHERE $6 AND tsv @@ tq.loose
             ORDER BY r LIMIT 50
         ), vec AS (
            SELECT owner_kind, owner_id, row_number() OVER (ORDER BY embedding <=> $2::vector) AS r
              FROM filt WHERE $2::text IS NOT NULL AND embedding IS NOT NULL
             ORDER BY embedding <=> $2::vector LIMIT 50
         ), fused AS (
            SELECT owner_kind, owner_id, sum(1.0 / (60 + r)) AS score
              FROM (SELECT * FROM kw UNION ALL SELECT * FROM vec) s GROUP BY owner_kind, owner_id
         )
         SELECT f.owner_kind, f.owner_id, filt.node_id, filt.node_name, filt.node_type, filt.text, f.score::float8 AS score
           FROM fused f JOIN filt USING (owner_kind, owner_id)
          ORDER BY f.score DESC LIMIT $3",
    )
    .bind(&q.text)
    .bind(qvec)
    .bind(limit)
    .bind(&q.type_)
    .bind(&q.trait_)
    .bind(use_kw)
    .fetch_all(pool)
    .await?;
    let hits = rows
        .iter()
        .map(|r| {
            json!({
                "kind": r.get::<String, _>("owner_kind"),
                "id": r.get::<Uuid, _>("owner_id"),
                "node_id": r.get::<Uuid, _>("node_id"),
                "node_name": r.get::<String, _>("node_name"),
                "node_type": r.get::<String, _>("node_type"),
                "text": r.get::<String, _>("text"),
                "score": (r.get::<f64, _>("score") * 10000.0).round() / 10000.0,
            })
        })
        .collect();
    Ok((hits, degraded))
}

#[derive(Debug, Default, Deserialize, schemars::JsonSchema)]
pub struct ResolveQuery {
    /// What the node is called in conversation: "the fridge", "Aunt Jane".
    pub name: String,
    #[serde(default, rename = "type")]
    pub type_: Option<String>,
    #[serde(default, rename = "trait")]
    pub trait_: Option<String>,
    /// Default 5, max 20.
    #[serde(default)]
    pub limit: Option<i64>,
}

/// Candidates for a name: exact name/alias matches, trigram similarity and
/// semantic similarity of the node cards, combined.
/// `unique_fields`: identity-key field names (serial, ...): an exact value
/// match on one of them counts like an exact name.
pub async fn resolve(pool: &PgPool, emb: &Embedder, q: &ResolveQuery, unique_fields: &[String]) -> Result<Vec<Value>> {
    let limit = q.limit.unwrap_or(5).clamp(1, 20);
    // Drop leading articles/possessives that people say but names lack.
    let cleaned = {
        let l = q.name.trim().to_lowercase();
        let mut s = l.as_str();
        for p in ["the ", "my ", "our ", "a ", "an "] {
            if let Some(rest) = s.strip_prefix(p) {
                s = rest;
            }
        }
        s.to_owned()
    };
    let qvec = emb.query(&q.name).await.ok().map(|v| vec_literal(&v));
    let rows = sqlx::query(
        "WITH cand AS (
            SELECT n.id, n.name, n.type, n.aliases,
                   CASE WHEN lower(n.name) = $1 OR $1 = ANY (SELECT lower(a) FROM unnest(n.aliases) a)
                          OR EXISTS (SELECT 1 FROM unnest($6::text[]) f WHERE lower(trim(n.props->>f)) = $1) THEN 1.0 ELSE 0 END AS exact,
                   greatest(similarity(lower(n.name), $1), similarity(lower(almanac_join(n.aliases)), $1),
                            word_similarity($1, lower(n.name || ' ' || almanac_join(n.aliases)))) AS trgm,
                   CASE WHEN $2::text IS NULL THEN 0
                        ELSE coalesce((SELECT 1 - (d.embedding <=> $2::vector) FROM docs d
                                        WHERE d.owner_kind = 'node' AND d.owner_id = n.id AND d.embedding IS NOT NULL), 0) END AS sem
              FROM nodes n
             WHERE n.deleted_at IS NULL
               AND ($3::text IS NULL OR n.type = $3) AND ($4::text IS NULL OR n.labels @> ARRAY[$4]::text[])
         )
         SELECT id, name, type, aliases, exact::float8, trgm::float8, sem::float8,
                (exact * 1.0 + trgm * 0.6 + greatest(sem - 0.5, 0) * 0.8)::float8 AS score
           FROM cand
          WHERE exact > 0 OR trgm > 0.25 OR sem > 0.6
          ORDER BY score DESC LIMIT $5",
    )
    .bind(&cleaned)
    .bind(qvec)
    .bind(&q.type_)
    .bind(&q.trait_)
    .bind(limit)
    .bind(unique_fields)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .iter()
        .map(|r| {
            let exact: f64 = r.get("exact");
            let trgm: f64 = r.get("trgm");
            let sem: f64 = r.get("sem");
            let why = if exact > 0.0 {
                "exact name, alias or identity key".to_owned()
            } else {
                format!("name similarity {trgm:.2}, meaning similarity {sem:.2}")
            };
            json!({
                "id": r.get::<Uuid, _>("id"),
                "name": r.get::<String, _>("name"),
                "type": r.get::<String, _>("type"),
                "aliases": r.get::<Vec<String>, _>("aliases"),
                "score": (r.get::<f64, _>("score") * 1000.0).round() / 1000.0,
                "why": why,
            })
        })
        .collect())
}
