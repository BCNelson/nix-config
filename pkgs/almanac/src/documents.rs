//! Documents: `document` nodes backed by a store (crate::stores), their
//! extracted text, and search across almanac's index and the stores' own.
//!
//! Attaching never copies a file: the node records `store` and `key`. Text is
//! extracted in the background (the store's OCR text, pdftotext, or the file
//! itself), kept whole in `doc_text` for reading, and split into chunks in
//! `docs` for keyword and semantic search.

use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Map, Value, json};
use sqlx::{PgPool, Row};
use uuid::Uuid;

use crate::app::App;
use crate::changeset::{self, Meta, Op, Outcome};
use crate::search::{self, SearchQuery};
use crate::stores::StoredDoc;

const CHUNK: usize = 1200;
const OVERLAP: usize = 200;
const MAX_CHUNKS: usize = 2000;
pub const MAX_UPLOAD: usize = 100 * 1024 * 1024;

pub struct AttachArgs<'a> {
    pub store: &'a str,
    pub key: &'a str,
    pub about: &'a [String],
    pub title: Option<&'a str>,
    pub kind: Option<&'a str>,
    pub filename: Option<&'a str>,
    pub actor: &'a str,
}

/// The node for a store object, if one exists.
async fn existing(pool: &PgPool, store: &str, key: &str) -> Result<Option<(Uuid, String)>> {
    let r = sqlx::query("SELECT id, name FROM nodes WHERE type = 'document' AND deleted_at IS NULL AND props @> jsonb_build_object('store', $1::text, 'key', $2::text) LIMIT 1")
        .bind(store)
        .bind(key)
        .fetch_optional(pool)
        .await?;
    Ok(r.map(|r| (r.get("id"), r.get("name"))))
}

/// Create (or reuse) the document node for a store object and link it to
/// `about`. Returns the changeset outcome and the node id.
pub async fn attach(app: &App, a: AttachArgs<'_>) -> Result<(Outcome, Option<Uuid>)> {
    let store = app.stores.get(a.store)?;
    let meta: StoredDoc = store.meta(a.key).await.with_context(|| format!("looking up {} in `{}`", a.key, a.store))?;
    let mut ops = Vec::new();
    let node_ref = match existing(&app.pool, a.store, a.key).await? {
        Some((id, _)) => id.to_string(),
        None => {
            let mut props = Map::new();
            props.insert("store".into(), json!(a.store));
            props.insert("key".into(), json!(meta.key));
            if let Some(f) = a.filename.map(str::to_owned).or(meta.filename.clone()) {
                props.insert("filename".into(), json!(f));
            }
            for (k, v) in [("mime", meta.mime.clone()), ("sha256", meta.sha256.clone()), ("url", meta.url.clone())] {
                if let Some(v) = v {
                    props.insert(k.into(), json!(v));
                }
            }
            if let Some(s) = meta.size {
                props.insert("size".into(), json!(s));
            }
            if let Some(k) = a.kind.filter(|k| !k.is_empty()) {
                props.insert("kind".into(), json!(k));
            }
            // Stores without titles (plain files) report the key; the
            // uploaded file's name is the better default there.
            let stem = a.filename.map(|f| f.rsplit_once('.').map(|(s, _)| s).unwrap_or(f).to_owned());
            let title = match a.title.filter(|t| !t.trim().is_empty()) {
                Some(t) => t.to_owned(),
                None if !meta.title.is_empty() && meta.title != meta.key => meta.title.clone(),
                None => stem.unwrap_or_else(|| meta.key.clone()),
            };
            // Two different files may share a title ("Owner's manual"); make
            // the name unique rather than tripping the duplicate check.
            let mut name = title.clone();
            let mut n = 2;
            while sqlx::query("SELECT 1 FROM nodes WHERE type = 'document' AND deleted_at IS NULL AND lower(name) = lower($1)").bind(&name).fetch_optional(&app.pool).await?.is_some() {
                name = format!("{title} ({n})");
                n += 1;
            }
            ops.push(Op::UpsertNode { id: None, tmp: Some("doc".into()), type_: Some("document".into()), name: Some(name), aliases: None, props: Some(props), traits: None, as_of: None });
            "tmp:doc".to_owned()
        }
    };
    for about in a.about {
        ops.push(Op::Relate { src: node_ref.clone(), type_: "about".into(), dst: about.clone(), props: None, valid_from: None, valid_to: None });
    }
    if ops.is_empty() {
        let id = node_ref.parse().ok();
        return Ok((Outcome { ok: true, warnings: vec!["already attached".into()], ..Default::default() }, id));
    }
    let cat = app.catalog().await;
    let out = changeset::apply(&app.pool, &cat, &ops, Meta { actor: a.actor, reason: "attach document", run_id: None }, false).await?;
    let id = out.created.get("doc").and_then(Value::as_str).and_then(|s| s.parse().ok()).or_else(|| node_ref.parse().ok());
    if out.committed {
        let _ = sqlx::query("SELECT pg_notify('almanac_docs', '')").execute(&app.pool).await;
    }
    Ok((out, id))
}

pub struct UploadArgs<'a> {
    pub store: Option<&'a str>,
    pub filename: &'a str,
    pub mime: Option<&'a str>,
    pub bytes: Vec<u8>,
    pub about: &'a [String],
    pub title: Option<&'a str>,
    pub kind: Option<&'a str>,
    pub actor: &'a str,
}

/// Put a file in a store, then attach it. Warns when the store cannot get
/// text out of this kind of file (an image in a store without OCR).
pub async fn upload(app: &App, u: UploadArgs<'_>) -> Result<(Outcome, Option<Uuid>)> {
    if u.bytes.len() > MAX_UPLOAD {
        bail!("file is larger than {} MB", MAX_UPLOAD / 1024 / 1024);
    }
    let store_name = u.store.map(str::to_owned).or_else(|| app.stores.default_upload.clone()).ok_or_else(|| anyhow!("no document store accepts uploads"))?;
    let store = app.stores.get(&store_name)?;
    let caps = store.caps();
    if !caps.upload {
        bail!("the `{store_name}` store does not accept uploads");
    }
    let mime = u.mime.filter(|m| !m.is_empty() && *m != "application/octet-stream").unwrap_or_else(|| crate::stores::guess_mime(u.filename)).to_owned();
    let mut warnings = Vec::new();
    if !caps.text_from(&mime) {
        let better: Vec<String> = app.stores.map.values().filter(|s| s.caps().upload && s.caps().text_from(&mime)).map(|s| s.name().to_owned()).collect();
        warnings.push(format!(
            "`{store_name}` cannot read text from {mime}, so this file will not be searchable{}",
            if better.is_empty() { String::new() } else { format!(" (`{}` can)", better.join("`, `")) }
        ));
    }
    let stored = store.put(u.filename, &mime, u.bytes).await?;
    let (mut out, id) = attach(app, AttachArgs { store: &store_name, key: &stored.key, about: u.about, title: u.title, kind: u.kind, filename: Some(u.filename), actor: u.actor }).await?;
    out.warnings.extend(warnings);
    Ok((out, id))
}

/// Split text into overlapping chunks on paragraph/line boundaries.
pub fn chunk(text: &str) -> Vec<String> {
    let text = text.replace("\r\n", "\n").replace('\u{c}', "\n");
    let mut out = Vec::new();
    let mut cur = String::new();
    for para in text.split("\n\n").flat_map(|p| {
        // Very long paragraphs (pdftotext -layout) are split on lines.
        if p.len() > CHUNK { p.split('\n').map(str::to_owned).collect::<Vec<_>>() } else { vec![p.to_owned()] }
    }) {
        let para = para.trim();
        if para.is_empty() {
            continue;
        }
        if !cur.is_empty() && cur.len() + para.len() + 2 > CHUNK {
            out.push(std::mem::take(&mut cur));
            // Carry the tail of the previous chunk for context.
            let prev = out.last().expect("just pushed");
            let start = prev.len().saturating_sub(OVERLAP);
            cur = prev[prev.ceil_char_boundary(start)..].to_owned();
        }
        if !cur.is_empty() {
            cur.push_str("\n\n");
        }
        // A single line longer than a chunk is cut hard.
        let mut p = para;
        while cur.len() + p.len() > CHUNK * 2 {
            let cut = p.floor_char_boundary(CHUNK);
            cur.push_str(&p[..cut]);
            out.push(std::mem::take(&mut cur));
            p = &p[cut..];
        }
        cur.push_str(p);
        if out.len() >= MAX_CHUNKS {
            break;
        }
    }
    if !cur.trim().is_empty() && out.len() < MAX_CHUNKS {
        out.push(cur);
    }
    out
}

/// Extract text for one document node and (re)write its chunks.
async fn extract_one(app: &App, node: Uuid, name: &str, store_name: &str, key: &str) -> Result<()> {
    let store = app.stores.get(store_name)?;
    let (status, error, text, modified) = match store.text(key).await {
        Ok(Some(t)) if !t.trim().is_empty() => ("ok", None, t, store.meta(key).await.ok().and_then(|m| m.modified)),
        Ok(_) => ("empty", None, String::new(), store.meta(key).await.ok().and_then(|m| m.modified)),
        Err(e) => ("error", Some(format!("{e:#}")), String::new(), None),
    };
    let chunks = chunk(&text);
    let mut tx = app.pool.begin().await?;
    sqlx::query("DELETE FROM docs WHERE owner_kind = 'chunk' AND node_id = $1").bind(node).execute(&mut *tx).await?;
    for (i, c) in chunks.iter().enumerate() {
        // The title travels with every chunk, so a hit says what it is from.
        sqlx::query("INSERT INTO docs (owner_kind, owner_id, node_id, text, seq) VALUES ('chunk', $1, $2, $3, $4)")
            .bind(Uuid::now_v7())
            .bind(node)
            .bind(format!("{name} (document, part {}): {c}", i + 1))
            .bind(i as i32)
            .execute(&mut *tx)
            .await?;
    }
    sqlx::query(
        "INSERT INTO doc_text (node_id, store, key, status, error, text, chunks, source_modified, extracted_at)
         VALUES ($1,$2,$3,$4,$5,$6,$7,$8, now())
         ON CONFLICT (node_id) DO UPDATE SET store = EXCLUDED.store, key = EXCLUDED.key, status = EXCLUDED.status, error = EXCLUDED.error,
             text = EXCLUDED.text, chunks = EXCLUDED.chunks, source_modified = EXCLUDED.source_modified, extracted_at = now()",
    )
    .bind(node)
    .bind(store_name)
    .bind(key)
    .bind(status)
    .bind(&error)
    .bind(&text)
    .bind(chunks.len() as i32)
    .bind(modified)
    .execute(&mut *tx)
    .await?;
    sqlx::query("SELECT pg_notify('almanac_embed', '')").execute(&mut *tx).await?;
    tx.commit().await?;
    match error {
        Some(e) => tracing::warn!("text extraction for {name} ({store_name}:{key}) failed: {e}"),
        None => tracing::info!("extracted {} chars, {} chunks from {name} ({store_name}:{key})", text.len(), chunks.len()),
    }
    Ok(())
}

/// Background worker: extract text for document nodes whose text is missing
/// or stale, and every few hours re-check stores whose copies can change
/// (Paperless re-OCRs and renames).
pub async fn worker(app: App) {
    if app.stores.map.is_empty() {
        return;
    }
    let mut listener = match sqlx::postgres::PgListener::connect_with(&app.pool).await {
        Ok(mut l) => l.listen("almanac_docs").await.ok().map(|_| l),
        Err(_) => None,
    };
    let mut last_refresh = std::time::Instant::now();
    loop {
        let rows = sqlx::query(
            "SELECT n.id, n.name, n.props->>'store' AS store, n.props->>'key' AS key FROM nodes n
               LEFT JOIN doc_text t ON t.node_id = n.id
              WHERE n.type = 'document' AND n.deleted_at IS NULL AND n.props ? 'store' AND n.props ? 'key'
                AND (t.node_id IS NULL OR t.store IS DISTINCT FROM n.props->>'store' OR t.key IS DISTINCT FROM n.props->>'key')
              LIMIT 5",
        )
        .fetch_all(&app.pool)
        .await;
        match rows {
            Ok(rows) if !rows.is_empty() => {
                for r in rows {
                    let (id, name, store, key): (Uuid, String, String, String) = (r.get("id"), r.get("name"), r.get("store"), r.get("key"));
                    if let Err(e) = extract_one(&app, id, &name, &store, &key).await {
                        tracing::warn!("text extraction for {name}: {e:#}");
                        // Record the failure so the queue moves on.
                        let _ = sqlx::query("INSERT INTO doc_text (node_id, store, key, status, error) VALUES ($1,$2,$3,'error',$4) ON CONFLICT (node_id) DO UPDATE SET store = EXCLUDED.store, key = EXCLUDED.key, status = 'error', error = EXCLUDED.error, extracted_at = now()")
                            .bind(id).bind(&store).bind(&key).bind(format!("{e:#}")).execute(&app.pool).await;
                    }
                }
                continue;
            }
            Ok(_) => {}
            Err(e) => tracing::warn!("document worker: {e:#}"),
        }
        if last_refresh.elapsed() > Duration::from_secs(6 * 3600) {
            last_refresh = std::time::Instant::now();
            refresh_changed(&app).await;
        }
        match listener.as_mut() {
            Some(l) => {
                let _ = tokio::time::timeout(Duration::from_secs(60), l.recv()).await;
            }
            None => tokio::time::sleep(Duration::from_secs(60)).await,
        }
    }
}

/// Queue documents whose store copy changed since extraction (or whose
/// extraction failed) for another pass.
async fn refresh_changed(app: &App) {
    let Ok(rows) = sqlx::query("SELECT node_id, store, key, status, source_modified FROM doc_text").fetch_all(&app.pool).await else { return };
    for r in rows {
        let (id, store, key, status, modified): (Uuid, String, String, String, Option<String>) = (r.get("node_id"), r.get("store"), r.get("key"), r.get("status"), r.get("source_modified"));
        let Ok(s) = app.stores.get(&store) else { continue };
        let stale = status == "error" || matches!(s.meta(&key).await, Ok(m) if m.modified.is_some() && m.modified != modified);
        if stale {
            let _ = sqlx::query("DELETE FROM doc_text WHERE node_id = $1").bind(id).execute(&app.pool).await;
        }
    }
}

/// Read a document's text: a window of `length` characters from `offset`.
pub async fn read(pool: &PgPool, node: Uuid, offset: usize, length: usize) -> Result<Value> {
    let r = sqlx::query("SELECT n.name, n.props, t.status, t.error, t.text FROM nodes n LEFT JOIN doc_text t ON t.node_id = n.id WHERE n.id = $1 AND n.type = 'document'")
        .bind(node)
        .fetch_optional(pool)
        .await?
        .ok_or_else(|| anyhow!("{node} is not a document"))?;
    let text: Option<String> = r.get("text");
    let status: Option<String> = r.get("status");
    let Some(text) = text else {
        return Ok(json!({"name": r.get::<String, _>("name"), "status": status.unwrap_or_else(|| "pending".into()), "text": "", "note": "text has not been extracted yet; try again shortly"}));
    };
    let total = text.chars().count();
    let length = length.clamp(1, 20_000);
    let window: String = text.chars().skip(offset).take(length).collect();
    Ok(json!({
        "name": r.get::<String, _>("name"),
        "props": r.get::<Value, _>("props"),
        "status": status,
        "error": r.get::<Option<String>, _>("error"),
        "total_chars": total,
        "offset": offset,
        "text": window,
        "more": offset + length < total,
    }))
}

/// Search documents: almanac's index of attached documents (chunks), plus each
/// store's own search, marking which store hits are already attached.
pub async fn search(app: &App, query: &str, store: Option<&str>, limit: usize) -> Result<Value> {
    let (hits, degraded) = search::search(&app.pool, &app.embedder, &SearchQuery { text: query.to_owned(), mode: None, type_: Some("document".into()), trait_: None, limit: Some(limit as i64) }).await?;
    let mut remote = Vec::new();
    let mut errors = Vec::new();
    for (name, s) in &app.stores.map {
        if store.is_some_and(|w| w != name) || !s.caps().search {
            continue;
        }
        match s.search(query, limit).await {
            Ok(docs) => {
                for d in docs {
                    let attached = existing(&app.pool, &d.store, &d.key).await?.map(|(id, _)| id);
                    let mut v = serde_json::to_value(&d)?;
                    v["attached"] = json!(attached);
                    remote.push(v);
                }
            }
            Err(e) => errors.push(format!("{name}: {e:#}")),
        }
    }
    Ok(json!({"attached": hits, "in_stores": remote, "degraded": degraded, "store_errors": errors}))
}
