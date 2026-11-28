//! Forge API steps for Forgejo/Gitea (and GitHub, whose REST shapes match
//! closely enough for these calls).
//!
//! forge.open_pr {repo, head, base: main, title, body, connection?}
//!   -> {number, url, files, lines_changed, head, base, created}
//!   An open PR for the same head is updated instead of duplicated, so a
//!   loop-back that reopens this step is idempotent.
//! forge.merge_pr {repo, pr, method: merge|rebase|squash, delete_branch?} -> {merged, merge_sha}
//! forge.comment {repo, issue, body, key?} -> {id, url, updated}
//!   With `key`, a previous comment carrying the same key is edited (one
//!   living status comment per key).

use serde_json::{Value, json};

use crate::config::Connection;
use crate::ctx::{StepCtx, StepError, StepResult, str_field};
use crate::steps::http::client;

struct Forge {
    api: String,
    auth: Option<String>,
    github: bool,
}

impl Forge {
    async fn new(ctx: &StepCtx, conn: &Connection, input: &Value) -> Result<Self, StepError> {
        let github = conn.kind == "github";
        let base = conn.url.clone().unwrap_or_else(|| "https://api.github.com".into());
        let api = if github { base.trim_end_matches('/').to_owned() } else { format!("{}/api/v1", base.trim_end_matches('/')) };
        // An audience means a Forgejo Authorized Integration: a fresh JWT
        // per step instead of a stored token.
        let auth = match &conn.audience {
            Some(aud) => Some(format!("Bearer {}", ctx.forge_jwt(aud, input).await?)),
            None => {
                let token = conn.secret().map_err(|e| StepError::fatal(format!("reading forge token: {e}")))?;
                token.map(|t| if github { format!("Bearer {t}") } else { format!("token {t}") })
            }
        };
        Ok(Self { api, auth, github })
    }

    async fn call(&self, method: reqwest::Method, path: &str, body: Option<Value>) -> Result<Value, StepError> {
        let mut req = client().request(method.clone(), format!("{}{path}", self.api)).header("Accept", "application/json");
        if let Some(a) = &self.auth {
            req = req.header("Authorization", a);
        }
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().await.map_err(|e| StepError::retryable(format!("{method} {path}: {e}")))?;
        let status = resp.status();
        let text = resp.text().await.unwrap_or_default();
        if !status.is_success() {
            let retryable = status.is_server_error() || status.as_u16() == 429;
            return Err(StepError { message: format!("{method} {path}: HTTP {status}: {}", text.chars().take(500).collect::<String>()), retryable, data: None, suspend_until: None });
        }
        Ok(serde_json::from_str(&text).unwrap_or(Value::Null))
    }
}

async fn forge_for(ctx: &StepCtx, input: &Value) -> Result<Forge, StepError> {
    let conn = match input.get("connection").and_then(Value::as_str) {
        Some(n) => ctx.config().connection(n).map_err(StepError::fatal)?.clone(),
        None => ctx
            .config()
            .connection_of_kind("forgejo")
            .or_else(|| ctx.config().connection_of_kind("github"))
            .map(|(_, c)| c.clone())
            .ok_or_else(|| StepError::fatal("no forgejo/github connection configured"))?,
    };
    Forge::new(ctx, &conn, input).await
}

fn number(v: &Value, field: &str) -> Result<u64, StepError> {
    match v.get(field) {
        Some(Value::Number(n)) => n.as_u64().ok_or_else(|| StepError::fatal(format!("`{field}` must be a positive integer"))),
        Some(Value::String(s)) => s.parse().map_err(|_| StepError::fatal(format!("`{field}` must be a number"))),
        _ => Err(StepError::fatal(format!("missing `{field}`"))),
    }
}

pub async fn open_pr(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let head = str_field(&input, "head")?;
    let base = input.get("base").and_then(Value::as_str).unwrap_or("main");
    let title = str_field(&input, "title")?;
    let body = input.get("body").and_then(Value::as_str).unwrap_or_default();
    let f = forge_for(ctx, &input).await?;
    use reqwest::Method;
    let open = f.call(Method::GET, &format!("/repos/{repo}/pulls?state=open&limit=50&per_page=50"), None).await?;
    let existing = open
        .as_array()
        .into_iter()
        .flatten()
        .find(|p| p.pointer("/head/ref").and_then(Value::as_str) == Some(head))
        .and_then(|p| p.get("number").and_then(Value::as_u64));
    let (pr, created) = match existing {
        Some(n) => (f.call(Method::PATCH, &format!("/repos/{repo}/pulls/{n}"), Some(json!({ "title": title, "body": body }))).await?, false),
        None => (
            f.call(Method::POST, &format!("/repos/{repo}/pulls"), Some(json!({ "head": head, "base": base, "title": title, "body": body }))).await?,
            true,
        ),
    };
    let n = pr.get("number").and_then(Value::as_u64).ok_or_else(|| StepError::retryable("forge returned no PR number"))?;
    let files = f.call(Method::GET, &format!("/repos/{repo}/pulls/{n}/files?limit=100&per_page=100"), None).await.unwrap_or(Value::Null);
    let mut names = Vec::new();
    let mut lines = 0u64;
    for file in files.as_array().into_iter().flatten() {
        if let Some(name) = file.get("filename").and_then(Value::as_str) {
            names.push(json!(name));
        }
        lines += file.get("additions").and_then(Value::as_u64).unwrap_or(0) + file.get("deletions").and_then(Value::as_u64).unwrap_or(0);
    }
    let url = pr.get("html_url").cloned().unwrap_or(Value::Null);
    ctx.log("system", format!("PR #{n} {} ({})", if created { "opened" } else { "updated" }, url.as_str().unwrap_or("")));
    Ok(json!({ "number": n, "url": url, "files": names, "lines_changed": lines, "head": head, "base": base, "created": created }))
}

pub async fn merge_pr(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let n = number(&input, "pr")?;
    let method = input.get("method").and_then(Value::as_str).unwrap_or("merge");
    let delete = input.get("delete_branch").and_then(Value::as_bool).unwrap_or(true);
    let f = forge_for(ctx, &input).await?;
    use reqwest::Method;
    if f.github {
        f.call(Method::PUT, &format!("/repos/{repo}/pulls/{n}/merge"), Some(json!({ "merge_method": method }))).await?;
    } else {
        f.call(Method::POST, &format!("/repos/{repo}/pulls/{n}/merge"), Some(json!({ "Do": method, "delete_branch_after_merge": delete }))).await?;
    }
    let pr = f.call(Method::GET, &format!("/repos/{repo}/pulls/{n}"), None).await?;
    let sha = pr.get("merge_commit_sha").cloned().unwrap_or(Value::Null);
    ctx.log("system", format!("PR #{n} merged ({})", sha.as_str().unwrap_or("?")));
    Ok(json!({ "merged": true, "merge_sha": sha, "number": n }))
}

pub async fn comment(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let n = number(&input, "issue")?;
    let body = str_field(&input, "body")?;
    let f = forge_for(ctx, &input).await?;
    use reqwest::Method;
    let (body, marker) = match input.get("key").and_then(Value::as_str) {
        Some(k) => {
            let m = format!("<!-- foreman:{k} -->");
            (format!("{body}\n\n{m}"), Some(m))
        }
        None => (body.to_owned(), None),
    };
    if let Some(m) = &marker {
        let comments = f.call(Method::GET, &format!("/repos/{repo}/issues/{n}/comments?limit=100&per_page=100"), None).await?;
        if let Some(id) = comments
            .as_array()
            .into_iter()
            .flatten()
            .find(|c| c.get("body").and_then(Value::as_str).is_some_and(|b| b.contains(m.as_str())))
            .and_then(|c| c.get("id").and_then(Value::as_u64))
        {
            let c = f.call(Method::PATCH, &format!("/repos/{repo}/issues/comments/{id}"), Some(json!({ "body": body }))).await?;
            return Ok(json!({ "id": id, "url": c.get("html_url"), "updated": true }));
        }
    }
    let c = f.call(Method::POST, &format!("/repos/{repo}/issues/{n}/comments"), Some(json!({ "body": body }))).await?;
    Ok(json!({ "id": c.get("id"), "url": c.get("html_url"), "updated": false }))
}
