//! Document stores: where the bytes of a `document` node live.
//!
//! Every store implements [`DocStore`]; several run side by side, each under a
//! name chosen in the configuration (`ALMANAC_STORES`, a JSON list). A
//! document node records `store` and `key`, so moving to a new kind of store is
//! a matter of adding an implementation, not changing the graph.
//!
//! * `fs`: plain files in a directory on the host, content-addressed by
//!   SHA-256 (uploading the same file twice stores it once). Text comes from
//!   the file itself (text formats) or `pdftotext` (PDFs). No search of its
//!   own: almanac indexes the text.
//! * `paperless`: a paperless-ngx instance over its REST API. Documents keep
//!   living (and being backed up, OCR'd, renamed) in Paperless; almanac links
//!   them, reads their OCR text and searches Paperless' own index.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

/// A file in a store, as the store describes it.
#[derive(Debug, Clone, Default, Serialize)]
pub struct StoredDoc {
    pub store: String,
    pub key: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filename: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created: Option<String>,
    /// Changes when the store's copy changes (re-OCR, edit); drives re-extraction.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    /// Matching text, for search results.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub snippet: Option<String>,
}

pub struct Fetched {
    pub bytes: Vec<u8>,
    pub mime: String,
    pub filename: Option<String>,
}

/// What a store can do. Stores differ a lot (Paperless OCRs scans and has
/// its own full-text index; plain files do neither), and callers check these
/// rather than the store's kind.
#[derive(Debug, Clone, Serialize)]
pub struct Caps {
    /// Accepts new files.
    pub upload: bool,
    /// Has its own search (beyond almanac's index of extracted text).
    pub search: bool,
    /// Turns images and scanned PDFs into text.
    pub ocr: bool,
    /// MIME types (or "type/*" families) it can get text out of without OCR.
    pub extracts: Vec<&'static str>,
    /// Serves a thumbnail image.
    pub thumbnails: bool,
    /// Can delete files (almanac never does so automatically).
    pub delete: bool,
    /// Processes uploads asynchronously (the key may take a while to appear).
    pub async_ingest: bool,
}

impl Caps {
    /// Can text be had from a file of this type, by extraction or OCR?
    pub fn text_from(&self, mime: &str) -> bool {
        let family = mime.split('/').next().unwrap_or("");
        let extracted = self.extracts.iter().any(|m| *m == mime || m.strip_suffix('*').is_some_and(|prefix| mime.starts_with(prefix)));
        extracted || (self.ocr && (family == "image" || mime == "application/pdf"))
    }
}

#[async_trait]
pub trait DocStore: Send + Sync {
    fn name(&self) -> &str;
    fn kind(&self) -> &'static str;
    fn caps(&self) -> Caps;
    /// Store a new file. Returns its key.
    async fn put(&self, filename: &str, mime: &str, bytes: Vec<u8>) -> Result<StoredDoc>;
    async fn meta(&self, key: &str) -> Result<StoredDoc>;
    async fn fetch(&self, key: &str) -> Result<Fetched>;
    /// The document's text, if the store can produce any.
    async fn text(&self, key: &str) -> Result<Option<String>>;
    /// The store's own search, for stores that have one.
    async fn search(&self, _query: &str, _limit: usize) -> Result<Vec<StoredDoc>> {
        Ok(Vec::new())
    }
    /// A small preview image, for stores with `thumbnails`.
    async fn thumbnail(&self, _key: &str) -> Result<Option<Fetched>> {
        Ok(None)
    }
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
enum StoreConfig {
    Fs {
        name: String,
        dir: PathBuf,
        #[serde(default)]
        pdftotext: Option<PathBuf>,
    },
    Paperless {
        name: String,
        url: String,
        #[serde(default)]
        public_url: Option<String>,
        /// A file holding the API token, or a systemd credential name
        /// (resolved in $CREDENTIALS_DIRECTORY).
        #[serde(default)]
        token_file: Option<PathBuf>,
        #[serde(default)]
        token_credential: Option<String>,
    },
}

#[derive(Clone, Default)]
pub struct Stores {
    pub map: BTreeMap<String, Arc<dyn DocStore>>,
    /// Where uploads go when the caller names no store.
    pub default_upload: Option<String>,
}

impl Stores {
    pub fn load(path: Option<&Path>, default_upload: Option<String>) -> Result<Self> {
        let Some(path) = path else { return Ok(Self::default()) };
        let text = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
        let configs: Vec<StoreConfig> = serde_json::from_str(&text).with_context(|| format!("parsing {}", path.display()))?;
        let mut map: BTreeMap<String, Arc<dyn DocStore>> = BTreeMap::new();
        for c in configs {
            let store: Arc<dyn DocStore> = match c {
                StoreConfig::Fs { name, dir, pdftotext } => Arc::new(FsStore::new(name, dir, pdftotext)?),
                StoreConfig::Paperless { name, url, public_url, token_file, token_credential } => {
                    let token_path = match (token_file, token_credential) {
                        (Some(p), _) => p,
                        (None, Some(c)) => PathBuf::from(std::env::var("CREDENTIALS_DIRECTORY").context("token_credential needs $CREDENTIALS_DIRECTORY")?).join(c),
                        (None, None) => bail!("paperless store `{name}`: token_file or token_credential is required"),
                    };
                    let token = std::fs::read_to_string(&token_path).with_context(|| format!("reading {}", token_path.display()))?.trim().to_owned();
                    Arc::new(PaperlessStore::new(name, url, public_url, token))
                }
            };
            if map.insert(store.name().to_owned(), store).is_some() {
                bail!("two document stores are named the same");
            }
        }
        let default_upload = default_upload.or_else(|| map.iter().find(|(_, s)| s.caps().upload).map(|(n, _)| n.clone()));
        Ok(Self { map, default_upload })
    }

    pub fn get(&self, name: &str) -> Result<&Arc<dyn DocStore>> {
        self.map.get(name).ok_or_else(|| anyhow!("no document store named `{name}` (have: {})", self.map.keys().cloned().collect::<Vec<_>>().join(", ")))
    }

    pub fn describe(&self) -> Vec<Value> {
        self.map
            .values()
            .map(|s| serde_json::json!({"name": s.name(), "kind": s.kind(), "caps": s.caps(), "default_upload": self.default_upload.as_deref() == Some(s.name())}))
            .collect()
    }
}

pub fn guess_mime(filename: &str) -> &'static str {
    let ext = filename.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    match ext.as_str() {
        "pdf" => "application/pdf",
        "txt" | "text" | "log" => "text/plain",
        "md" | "markdown" => "text/markdown",
        "csv" => "text/csv",
        "json" => "application/json",
        "html" | "htm" => "text/html",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "doc" => "application/msword",
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "zip" => "application/zip",
        _ => "application/octet-stream",
    }
}

// ---------------------------------------------------------------------------

pub struct FsStore {
    name: String,
    dir: PathBuf,
    pdftotext: Option<PathBuf>,
}

impl FsStore {
    pub fn new(name: String, dir: PathBuf, pdftotext: Option<PathBuf>) -> Result<Self> {
        std::fs::create_dir_all(&dir).with_context(|| format!("document store `{name}`: creating {}", dir.display()))?;
        Ok(Self { name, dir, pdftotext })
    }

    /// Keys are "<sha256>.<ext>": checked, so a key can never leave the directory.
    fn path(&self, key: &str) -> Result<PathBuf> {
        let (hash, ext) = key.split_once('.').unwrap_or((key, ""));
        let ok = hash.len() == 64
            && hash.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            && ext.len() <= 10
            && ext.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit());
        if !ok {
            bail!("not a key of the `{}` store: {key}", self.name);
        }
        Ok(self.dir.join(&hash[..2]).join(key))
    }
}

#[async_trait]
impl DocStore for FsStore {
    fn name(&self) -> &str {
        &self.name
    }
    fn kind(&self) -> &'static str {
        "fs"
    }
    fn caps(&self) -> Caps {
        let mut extracts = vec!["text/*", "application/json"];
        if self.pdftotext.is_some() {
            // Only PDFs with a text layer: scans come out empty (no OCR here).
            extracts.push("application/pdf");
        }
        Caps { upload: true, search: false, ocr: false, extracts, thumbnails: false, delete: false, async_ingest: false }
    }

    async fn put(&self, filename: &str, mime: &str, bytes: Vec<u8>) -> Result<StoredDoc> {
        let hash: String = Sha256::digest(&bytes).iter().map(|b| format!("{b:02x}")).collect();
        let ext: String = filename.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase()).filter(|e| e.len() <= 10 && e.bytes().all(|b| b.is_ascii_alphanumeric())).unwrap_or_default();
        let key = if ext.is_empty() { hash.clone() } else { format!("{hash}.{ext}") };
        let path = self.path(&key)?;
        let size = bytes.len() as u64;
        if !tokio::fs::try_exists(&path).await.unwrap_or(false) {
            let parent = path.parent().expect("has a parent");
            tokio::fs::create_dir_all(parent).await?;
            // Write then rename, so a crash never leaves a truncated file under the final name.
            let tmp = parent.join(format!(".{key}.tmp"));
            tokio::fs::write(&tmp, &bytes).await?;
            tokio::fs::rename(&tmp, &path).await?;
        }
        Ok(StoredDoc {
            store: self.name.clone(),
            key,
            title: filename.rsplit_once('.').map(|(b, _)| b).unwrap_or(filename).to_owned(),
            filename: Some(filename.to_owned()),
            mime: Some(mime.to_owned()),
            size: Some(size),
            sha256: Some(hash),
            ..Default::default()
        })
    }

    async fn meta(&self, key: &str) -> Result<StoredDoc> {
        let path = self.path(key)?;
        let md = tokio::fs::metadata(&path).await.with_context(|| format!("{key} is not in the `{}` store", self.name))?;
        Ok(StoredDoc {
            store: self.name.clone(),
            key: key.to_owned(),
            title: key.to_owned(),
            mime: Some(guess_mime(key).to_owned()),
            size: Some(md.len()),
            sha256: Some(key.split('.').next().unwrap_or(key).to_owned()),
            ..Default::default()
        })
    }

    async fn fetch(&self, key: &str) -> Result<Fetched> {
        let path = self.path(key)?;
        let bytes = tokio::fs::read(&path).await.with_context(|| format!("{key} is not in the `{}` store", self.name))?;
        Ok(Fetched { bytes, mime: guess_mime(key).to_owned(), filename: None })
    }

    async fn text(&self, key: &str) -> Result<Option<String>> {
        let path = self.path(key)?;
        match guess_mime(key) {
            "text/plain" | "text/markdown" | "text/csv" | "application/json" | "text/html" => {
                let b = tokio::fs::read(&path).await?;
                Ok(Some(String::from_utf8_lossy(&b).into_owned()))
            }
            "application/pdf" => {
                let Some(bin) = &self.pdftotext else { return Ok(None) };
                let out = tokio::time::timeout(Duration::from_secs(180), tokio::process::Command::new(bin).arg("-layout").arg(&path).arg("-").kill_on_drop(true).output())
                    .await
                    .map_err(|_| anyhow!("pdftotext timed out"))??;
                if !out.status.success() {
                    bail!("pdftotext failed: {}", String::from_utf8_lossy(&out.stderr).trim());
                }
                Ok(Some(String::from_utf8_lossy(&out.stdout).into_owned()))
            }
            // Images and office files: no OCR here; scans belong in Paperless.
            _ => Ok(None),
        }
    }
}

// ---------------------------------------------------------------------------

pub struct PaperlessStore {
    name: String,
    url: String,
    public_url: String,
    token: String,
    http: reqwest::Client,
}

impl PaperlessStore {
    pub fn new(name: String, url: String, public_url: Option<String>, token: String) -> Self {
        let url = url.trim_end_matches('/').to_owned();
        let public_url = public_url.unwrap_or_else(|| url.clone()).trim_end_matches('/').to_owned();
        let http = reqwest::Client::builder().timeout(Duration::from_secs(120)).build().expect("reqwest client");
        Self { name, url, public_url, token, http }
    }

    fn id(key: &str) -> Result<u64> {
        key.parse().map_err(|_| anyhow!("a paperless key is a document id, got `{key}`"))
    }

    /// No pinned API version: Paperless drops old ones (romeo's refuses 5 and
    /// 7 with 406), and the fields read here are the same in all of them.
    async fn get_json(&self, path: &str) -> Result<Value> {
        let r = self.http.get(format!("{}{path}", self.url)).header("Authorization", format!("Token {}", self.token)).header("Accept", "application/json").send().await.context("paperless unreachable")?;
        let status = r.status();
        if !status.is_success() {
            bail!("paperless {status} for {path}");
        }
        Ok(r.json().await?)
    }

    fn doc(&self, v: &Value) -> StoredDoc {
        let id = v.get("id").and_then(Value::as_u64).unwrap_or(0);
        let snippet = v.pointer("/__search_hit__/highlights").and_then(Value::as_str).map(strip_tags);
        StoredDoc {
            store: self.name.clone(),
            key: id.to_string(),
            title: v.get("title").and_then(Value::as_str).unwrap_or("").to_owned(),
            filename: v.get("original_file_name").and_then(Value::as_str).map(str::to_owned),
            mime: v.get("mime_type").and_then(Value::as_str).map(str::to_owned),
            created: v.get("created").and_then(Value::as_str).map(str::to_owned),
            modified: v.get("modified").and_then(Value::as_str).map(str::to_owned),
            url: Some(format!("{}/documents/{id}/details", self.public_url)),
            snippet,
            ..Default::default()
        }
    }
}

fn strip_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut in_tag = false;
    for c in s.chars() {
        match c {
            '<' => in_tag = true,
            '>' => in_tag = false,
            c if !in_tag => out.push(c),
            _ => {}
        }
    }
    out
}

#[async_trait]
impl DocStore for PaperlessStore {
    fn name(&self) -> &str {
        &self.name
    }
    fn kind(&self) -> &'static str {
        "paperless"
    }
    fn caps(&self) -> Caps {
        // Paperless OCRs images and scans (tesseract) and converts office
        // files through Tika/Gotenberg; romeo's instance has Tika enabled.
        Caps {
            upload: true,
            search: true,
            ocr: true,
            extracts: vec!["application/pdf", "text/*", "application/msword", "application/vnd.openxmlformats-officedocument.*", "message/rfc822"],
            thumbnails: true,
            delete: false,
            async_ingest: true,
        }
    }

    /// Hand the file to Paperless' consumer and wait for the document id.
    /// OCR can take a while; past two minutes, the caller is told to attach
    /// it later from Paperless.
    async fn put(&self, filename: &str, mime: &str, bytes: Vec<u8>) -> Result<StoredDoc> {
        let title = filename.rsplit_once('.').map(|(b, _)| b).unwrap_or(filename).to_owned();
        let part = reqwest::multipart::Part::bytes(bytes).file_name(filename.to_owned()).mime_str(mime)?;
        let form = reqwest::multipart::Form::new().part("document", part).text("title", title);
        let r = self
            .http
            .post(format!("{}/api/documents/post_document/", self.url))
            .header("Authorization", format!("Token {}", self.token))
            .multipart(form)
            .send()
            .await
            .context("paperless unreachable")?;
        let status = r.status();
        let body: Value = r.json().await.unwrap_or(Value::Null);
        if !status.is_success() {
            bail!("paperless rejected the upload ({status}): {body}");
        }
        let task = body.as_str().ok_or_else(|| anyhow!("paperless returned no task id: {body}"))?.to_owned();
        for _ in 0..60 {
            tokio::time::sleep(Duration::from_secs(2)).await;
            let t = self.get_json(&format!("/api/tasks/?task_id={task}")).await?;
            let Some(t) = t.as_array().and_then(|a| a.first()) else { continue };
            match t.get("status").and_then(Value::as_str) {
                Some("SUCCESS") => {
                    let id = t.get("related_document").and_then(|v| v.as_str().map(str::to_owned).or_else(|| v.as_u64().map(|n| n.to_string()))).ok_or_else(|| anyhow!("paperless finished without a document id"))?;
                    return self.meta(&id).await;
                }
                Some("FAILURE") => bail!("paperless could not consume it: {}", t.get("result").and_then(Value::as_str).unwrap_or("?")),
                _ => {}
            }
        }
        bail!("paperless is still processing it (task {task}); attach it from Paperless once it appears")
    }

    async fn meta(&self, key: &str) -> Result<StoredDoc> {
        let v = self.get_json(&format!("/api/documents/{}/", Self::id(key)?)).await?;
        Ok(self.doc(&v))
    }

    async fn fetch(&self, key: &str) -> Result<Fetched> {
        let r = self
            .http
            .get(format!("{}/api/documents/{}/download/", self.url, Self::id(key)?))
            .header("Authorization", format!("Token {}", self.token))
            .send()
            .await
            .context("paperless unreachable")?;
        let status = r.status();
        if !status.is_success() {
            bail!("paperless {status} downloading {key}");
        }
        let mime = r.headers().get("content-type").and_then(|v| v.to_str().ok()).unwrap_or("application/octet-stream").to_owned();
        let filename = r
            .headers()
            .get("content-disposition")
            .and_then(|v| v.to_str().ok())
            .and_then(|d| d.split("filename=").nth(1))
            .map(|f| f.trim_matches(['"', ';', ' ']).to_owned());
        Ok(Fetched { bytes: r.bytes().await?.to_vec(), mime, filename })
    }

    async fn text(&self, key: &str) -> Result<Option<String>> {
        let v = self.get_json(&format!("/api/documents/{}/", Self::id(key)?)).await?;
        Ok(v.get("content").and_then(Value::as_str).map(str::to_owned).filter(|s| !s.trim().is_empty()))
    }

    async fn thumbnail(&self, key: &str) -> Result<Option<Fetched>> {
        let r = self
            .http
            .get(format!("{}/api/documents/{}/thumb/", self.url, Self::id(key)?))
            .header("Authorization", format!("Token {}", self.token))
            .send()
            .await
            .context("paperless unreachable")?;
        if !r.status().is_success() {
            return Ok(None);
        }
        let mime = r.headers().get("content-type").and_then(|v| v.to_str().ok()).unwrap_or("image/webp").to_owned();
        Ok(Some(Fetched { bytes: r.bytes().await?.to_vec(), mime, filename: None }))
    }

    async fn search(&self, query: &str, limit: usize) -> Result<Vec<StoredDoc>> {
        let q: String = query.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect();
        let v = self.get_json(&format!("/api/documents/?query={q}&page_size={}", limit.clamp(1, 50))).await?;
        Ok(v.get("results").and_then(Value::as_array).map(|a| a.iter().map(|d| self.doc(d)).collect()).unwrap_or_default())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn fs_store_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let s = FsStore::new("files".into(), dir.path().to_owned(), None).unwrap();
        let d = s.put("Manual.TXT", "text/plain", b"ice maker: hold 3s".to_vec()).await.unwrap();
        assert!(d.key.ends_with(".txt"));
        // Same bytes, same key.
        assert_eq!(s.put("other.txt", "text/plain", b"ice maker: hold 3s".to_vec()).await.unwrap().key, d.key);
        assert_eq!(s.text(&d.key).await.unwrap().as_deref(), Some("ice maker: hold 3s"));
        assert_eq!(s.fetch(&d.key).await.unwrap().bytes, b"ice maker: hold 3s");
        assert!(s.path("../../etc/passwd").is_err());
        assert!(s.path(&format!("{}.p/f", "a".repeat(64))).is_err());
    }

    #[test]
    fn caps_decide_where_text_comes_from() {
        let fs = FsStore::new("files".into(), tempfile::tempdir().unwrap().keep(), Some("pdftotext".into())).unwrap().caps();
        assert!(fs.text_from("text/markdown") && fs.text_from("application/pdf"));
        assert!(!fs.text_from("image/jpeg"));
        let pl = PaperlessStore::new("paperless".into(), "http://x".into(), None, "t".into()).caps();
        assert!(pl.text_from("image/jpeg") && pl.text_from("application/vnd.openxmlformats-officedocument.wordprocessingml.document"));
    }

    #[test]
    fn highlights_are_stripped() {
        assert_eq!(strip_tags("the <span class=\"match\">ice</span> maker"), "the ice maker");
    }
}
