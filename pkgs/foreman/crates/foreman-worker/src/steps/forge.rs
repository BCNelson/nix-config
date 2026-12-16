//! Forge API steps for Forgejo/Gitea (and GitHub, whose REST shapes match
//! closely enough for these calls).
//!
//! forge.open_pr {repo, head, base: main, title, body, connection?}
//!   -> {number, url, files, lines_changed, head, base, created}
//!   An open PR for the same head is updated instead of duplicated, so a
//!   loop-back that reopens this step is idempotent.
//! forge.merge_pr {repo, pr, method: merge|rebase|squash, delete_branch?} -> {merged, merge_sha}
//! forge.issue {repo, key, title, body, close?, reopen_within?, link_within?, alias_of?}
//!   -> {number, url, created, reopened, closed, joined, previous}
//!   One issue per key: opened once, then commented on; `close` closes it. A
//!   closed one is reopened only within `reopen_within`; past that a new
//!   issue is opened that links the old one. `alias_of` joins a key with no
//!   open issue to another open foreman issue (one cause, several alerts).
//! forge.issue_find {repo, key, within?, window?, comments?}
//!   -> {found, number, open, body, comments, occurrences, ...}
//!   Read-only history for a key (prior diagnosis, how often it recurred).
//! forge.issue_list {repo, prefix?, contains?, within?, exclude?, limit?}
//!   -> {issues: [{number, title, url, created_at, updated_at, body}], numbers}
//!   Open foreman issues, to spot that a new alert is an existing problem.
//! forge.pr_list {repo, head_prefix?, exclude_head?, limit?}
//!   -> {prs: [{number, title, url, head, body, files}], numbers}
//!   Open PRs, to spot that a fix is already proposed.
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

/// An optional issue/PR number that may arrive as a number, a rendered
/// template string, or an empty/`none`/0 placeholder (= absent).
fn opt_number(v: Option<&Value>) -> Option<u64> {
    match v? {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
    .filter(|n| *n > 0)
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

/// forge.issue {repo, key, title, body, close?} -> {number, url, created, closed}
///
/// One open issue per `key` (a marker in its body): the first call opens it,
/// later calls add `body` as a comment. With `close: true` the open issue
/// (if any) gets `body` as a closing comment and is closed; with no open
/// issue nothing is posted (`number` is null).
/// Marks a comment that records another occurrence (anything but a close),
/// so `occurrences` can count them.
const FIRE_MARKER: &str = "<!-- foreman:fire -->";

fn issue_marker(key: &str) -> String {
    format!("<!-- foreman:issue:{key} -->")
}

fn duration_field(input: &Value, name: &str, default: Option<&str>) -> Result<Option<chrono::Duration>, StepError> {
    let Some(s) = input.get(name).and_then(Value::as_str).or(default) else { return Ok(None) };
    let d = humantime::parse_duration(s).map_err(|e| StepError::fatal(format!("`{name}`: invalid duration `{s}`: {e}")))?;
    Ok(Some(chrono::Duration::from_std(d).map_err(|e| StepError::fatal(format!("`{name}`: {e}")))?))
}

fn time_of(v: &Value, field: &str) -> Option<chrono::DateTime<chrono::Utc>> {
    v.get(field).and_then(Value::as_str).and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok()).map(|t| t.with_timezone(&chrono::Utc))
}

fn strip_markers(body: &str) -> String {
    body.lines().filter(|l| !l.trim_start().starts_with("<!-- foreman:")).collect::<Vec<_>>().join("\n").trim().to_owned()
}

fn clip(s: &str, max: usize) -> String {
    if s.len() <= max {
        return s.to_owned();
    }
    let mut cut = max;
    while !s.is_char_boundary(cut) {
        cut -= 1;
    }
    format!("{}…", &s[..cut])
}

/// The open issue for a key, else the newest closed one updated within
/// `lookback` (closed issues are listed with `since`, so the scan is bounded
/// by time, not just by pages).
async fn find_issue(f: &Forge, repo: &str, marker: &str, lookback: Option<chrono::Duration>) -> Result<Option<Value>, StepError> {
    use reqwest::Method;
    let has = |i: &Value| i.get("body").and_then(Value::as_str).is_some_and(|b| b.contains(marker));
    for page in 1..=5 {
        let list = f.call(Method::GET, &format!("/repos/{repo}/issues?state=open&type=issues&limit=50&per_page=50&page={page}"), None).await?;
        let items = list.as_array().cloned().unwrap_or_default();
        if let Some(i) = items.iter().find(|i| has(i)) {
            return Ok(Some(i.clone()));
        }
        if items.len() < 50 {
            break;
        }
    }
    let Some(lookback) = lookback else { return Ok(None) };
    let since = (chrono::Utc::now() - lookback).to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
    for page in 1..=5 {
        let list = f.call(Method::GET, &format!("/repos/{repo}/issues?state=closed&type=issues&since={since}&limit=50&per_page=50&page={page}"), None).await?;
        let items = list.as_array().cloned().unwrap_or_default();
        // Listed newest first: the first match is the latest issue for the key.
        if let Some(i) = items.iter().find(|i| has(i)) {
            return Ok(Some(i.clone()));
        }
        if items.len() < 50 {
            break;
        }
    }
    Ok(None)
}

fn number_of(i: &Value) -> Result<u64, StepError> {
    i.get("number").and_then(Value::as_u64).ok_or_else(|| StepError::retryable("issue without a number"))
}

/// forge.issue_find {repo, key, within: 90d, window: 7d, comments: 10}
///   -> {found, number, url, state, open, closed_at, title, body, comments: [{body, at}], occurrences, last_at}
/// Read-only: what foreman already knows about a key, for an agent's prompt.
/// `occurrences` counts the times the key was opened, reopened or updated
/// (not closed) within `window`.
pub async fn issue_find(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let key = str_field(&input, "key")?;
    let within = duration_field(&input, "within", Some("90d"))?;
    let window = duration_field(&input, "window", Some("7d"))?.unwrap_or_default();
    let keep = input.get("comments").and_then(Value::as_u64).unwrap_or(10) as usize;
    let f = forge_for(ctx, &input).await?;
    let Some(i) = find_issue(&f, repo, &issue_marker(key), within).await? else {
        ctx.log("system", format!("no issue for {key}"));
        return Ok(json!({ "found": false, "number": null, "open": false, "comments": [], "occurrences": 0 }));
    };
    let n = number_of(&i)?;
    let comments = f.call(reqwest::Method::GET, &format!("/repos/{repo}/issues/{n}/comments"), None).await?;
    let comments = comments.as_array().cloned().unwrap_or_default();
    let cutoff = chrono::Utc::now() - window;
    let mut occurrences = usize::from(time_of(&i, "created_at").is_some_and(|t| t >= cutoff));
    let mut last_at = i.get("created_at").cloned().unwrap_or(Value::Null);
    for c in &comments {
        if c.get("body").and_then(Value::as_str).is_some_and(|b| b.contains(FIRE_MARKER)) {
            last_at = c.get("created_at").cloned().unwrap_or(Value::Null);
            if time_of(c, "created_at").is_some_and(|t| t >= cutoff) {
                occurrences += 1;
            }
        }
    }
    let recent: Vec<Value> = comments[comments.len().saturating_sub(keep)..]
        .iter()
        .map(|c| json!({ "body": clip(&strip_markers(c.get("body").and_then(Value::as_str).unwrap_or("")), 2000), "at": c.get("created_at") }))
        .collect();
    let open = i.get("state").and_then(Value::as_str) == Some("open");
    ctx.log("system", format!("issue #{n} ({}) for {key}: {occurrences} occurrence(s) in the window", if open { "open" } else { "closed" }));
    Ok(json!({
        "found": true,
        "number": n,
        "url": i.get("html_url"),
        "state": i.get("state"),
        "open": open,
        "closed_at": i.get("closed_at"),
        "title": i.get("title"),
        "body": clip(&strip_markers(i.get("body").and_then(Value::as_str).unwrap_or("")), 4000),
        "comments": recent,
        "occurrences": occurrences,
        "last_at": last_at,
    }))
}

/// forge.issue {repo, key, title, body, close?, reopen_within?, link_within: 90d, alias_of?}
///   -> {number, url, created, reopened, closed, joined, previous}
/// One issue per key. An open one gets `body` as a comment (and is closed
/// with `close`). Otherwise, with `alias_of` naming another open foreman
/// issue, the key joins that issue: its marker is added to that issue's body
/// (so every later call for the key lands there) and `body` is posted as a
/// comment. Otherwise an issue for the key closed within `reopen_within` is
/// reopened with `body` as a comment; with no `reopen_within`, or one closed
/// longer ago, a new issue is opened, linking the previous one if it was
/// updated within `link_within`.
pub async fn issue(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let key = str_field(&input, "key")?;
    let body = str_field(&input, "body")?;
    let close = input.get("close").and_then(Value::as_bool).unwrap_or(false);
    let reopen_within = duration_field(&input, "reopen_within", None)?;
    let link_within = duration_field(&input, "link_within", Some("90d"))?;
    let alias_of = opt_number(input.get("alias_of"));
    let marker = issue_marker(key);
    let f = forge_for(ctx, &input).await?;
    use reqwest::Method;
    let lookback = if close { None } else { [reopen_within, link_within].into_iter().flatten().max() };
    let found = find_issue(&f, repo, &marker, lookback).await?;
    let url_of = |v: &Value| v.get("html_url").cloned().unwrap_or(Value::Null);
    let out = |n: Option<u64>, url: Value, created: bool, reopened: bool, closed: bool, joined: bool, previous: Option<u64>| {
        json!({ "number": n, "url": url, "created": created, "reopened": reopened, "closed": closed, "joined": joined, "previous": previous })
    };
    let open = found.as_ref().filter(|i| i.get("state").and_then(Value::as_str) == Some("open"));
    if let Some(i) = open {
        let n = number_of(i)?;
        let comment = if close { body.to_owned() } else { format!("{body}\n\n{FIRE_MARKER}") };
        f.call(Method::POST, &format!("/repos/{repo}/issues/{n}/comments"), Some(json!({ "body": comment }))).await?;
        if close {
            f.call(Method::PATCH, &format!("/repos/{repo}/issues/{n}"), Some(json!({ "state": "closed" }))).await?;
        }
        ctx.log("system", format!("issue #{n} {}", if close { "closed" } else { "updated" }));
        return Ok(out(Some(n), url_of(i), false, false, close, false, None));
    }
    if close {
        ctx.log("system", format!("no open issue for {key}; nothing to close"));
        return Ok(out(None, Value::Null, false, false, false, false, None));
    }
    // Join another open foreman issue (the same cause seen through another
    // alert). Only an open issue that foreman itself filed: never attach a
    // key to a human's issue or revive a closed one. The body edit is a
    // read-modify-write; callers serialize joins per host, so two joins
    // racing on one issue isn't a case worth a lock.
    if let Some(a) = alias_of {
        let target = f.call(Method::GET, &format!("/repos/{repo}/issues/{a}"), None).await?;
        let tb = target.get("body").and_then(Value::as_str).unwrap_or_default();
        let is_open = target.get("state").and_then(Value::as_str) == Some("open");
        if is_open && target.get("pull_request").is_none_or(Value::is_null) && tb.contains("<!-- foreman:issue:") {
            if !tb.contains(&marker) {
                f.call(Method::PATCH, &format!("/repos/{repo}/issues/{a}"), Some(json!({ "body": format!("{}\n{marker}", tb.trim_end()) }))).await?;
            }
            f.call(Method::POST, &format!("/repos/{repo}/issues/{a}/comments"), Some(json!({ "body": format!("{body}\n\n{FIRE_MARKER}") }))).await?;
            ctx.log("system", format!("{key} joined issue #{a}"));
            return Ok(out(Some(a), url_of(&target), false, false, false, true, None));
        }
        ctx.log("system", format!("alias_of #{a} is not an open foreman issue; handling {key} on its own"));
    }
    let previous = found;
    if let (Some(p), Some(limit)) = (&previous, reopen_within) {
        let closed_at = time_of(p, "closed_at").or_else(|| time_of(p, "updated_at"));
        if closed_at.is_some_and(|t| t >= chrono::Utc::now() - limit) {
            let n = number_of(p)?;
            f.call(Method::PATCH, &format!("/repos/{repo}/issues/{n}"), Some(json!({ "state": "open" }))).await?;
            f.call(Method::POST, &format!("/repos/{repo}/issues/{n}/comments"), Some(json!({ "body": format!("{body}\n\n{FIRE_MARKER}") }))).await?;
            ctx.log("system", format!("issue #{n} reopened"));
            return Ok(out(Some(n), url_of(p), false, true, false, false, None));
        }
    }
    let title = str_field(&input, "title")?;
    let prev_n = previous.as_ref().and_then(|p| p.get("number")).and_then(Value::as_u64);
    let see = prev_n.map(|p| format!("\n\nPreviously #{p}.")).unwrap_or_default();
    let i = f.call(Method::POST, &format!("/repos/{repo}/issues"), Some(json!({ "title": title, "body": format!("{body}{see}\n\n{marker}") }))).await?;
    let n = i.get("number").and_then(Value::as_u64).ok_or_else(|| StepError::retryable("forge returned no issue number"))?;
    ctx.log("system", format!("issue #{n} opened ({})", url_of(&i).as_str().unwrap_or("")));
    Ok(out(Some(n), url_of(&i), true, false, false, false, prev_n))
}

/// forge.issue_list {repo, prefix: "", contains?, within: 14d, exclude?, limit: 10}
///   -> {issues: [{number, title, url, created_at, updated_at, body}], numbers: [n]}
/// Open issues foreman filed (a `foreman:issue:<prefix>` marker), updated
/// within `within`, newest first. `contains` keeps only titles containing
/// it (e.g. a host name); `exclude` drops one issue (the caller's own).
/// For an agent to tell "a new problem" from "another face of an open one".
pub async fn issue_list(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let prefix = input.get("prefix").and_then(Value::as_str).unwrap_or_default();
    let marker = format!("<!-- foreman:issue:{prefix}");
    let contains = input.get("contains").and_then(Value::as_str).filter(|s| !s.is_empty());
    let within = duration_field(&input, "within", Some("14d"))?;
    let exclude = opt_number(input.get("exclude"));
    let limit = input.get("limit").and_then(Value::as_u64).unwrap_or(10) as usize;
    let f = forge_for(ctx, &input).await?;
    let since = within.map(|w| format!("&since={}", (chrono::Utc::now() - w).to_rfc3339_opts(chrono::SecondsFormat::Secs, true))).unwrap_or_default();
    let mut issues = Vec::new();
    'pages: for page in 1..=5 {
        let list = f.call(reqwest::Method::GET, &format!("/repos/{repo}/issues?state=open&type=issues&limit=50&per_page=50&page={page}{since}"), None).await?;
        let items = list.as_array().cloned().unwrap_or_default();
        for i in &items {
            let body = i.get("body").and_then(Value::as_str).unwrap_or_default();
            let title = i.get("title").and_then(Value::as_str).unwrap_or_default();
            let n = i.get("number").and_then(Value::as_u64);
            if !body.contains(&marker) || n.is_none() || n == exclude || contains.is_some_and(|c| !title.contains(c)) {
                continue;
            }
            issues.push(json!({
                "number": n,
                "title": title,
                "url": i.get("html_url"),
                "created_at": i.get("created_at"),
                "updated_at": i.get("updated_at"),
                "body": clip(&strip_markers(body), 1500),
            }));
            if issues.len() >= limit {
                break 'pages;
            }
        }
        if items.len() < 50 {
            break;
        }
    }
    let numbers: Vec<Value> = issues.iter().map(|i| i["number"].clone()).collect();
    ctx.log("system", format!("{} open foreman issue(s){}", issues.len(), contains.map(|c| format!(" for {c}")).unwrap_or_default()));
    Ok(json!({ "issues": issues, "numbers": numbers }))
}

/// forge.pr_list {repo, head_prefix: "", exclude_head?, limit: 20}
///   -> {prs: [{number, title, url, head, body, files}], numbers: [n]}
/// Open PRs whose head branch starts with `head_prefix`, with the files each
/// one touches, so an agent can see that a fix is already proposed.
pub async fn pr_list(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let prefix = input.get("head_prefix").and_then(Value::as_str).unwrap_or_default();
    let exclude = input.get("exclude_head").and_then(Value::as_str).filter(|s| !s.is_empty());
    let limit = input.get("limit").and_then(Value::as_u64).unwrap_or(20) as usize;
    let f = forge_for(ctx, &input).await?;
    use reqwest::Method;
    let open = f.call(Method::GET, &format!("/repos/{repo}/pulls?state=open&limit=50&per_page=50"), None).await?;
    let mut prs = Vec::new();
    for p in open.as_array().into_iter().flatten() {
        let head = p.pointer("/head/ref").and_then(Value::as_str).unwrap_or_default();
        let Some(n) = p.get("number").and_then(Value::as_u64) else { continue };
        if !head.starts_with(prefix) || Some(head) == exclude {
            continue;
        }
        let files = f.call(Method::GET, &format!("/repos/{repo}/pulls/{n}/files?limit=100&per_page=100"), None).await.unwrap_or(Value::Null);
        let files: Vec<Value> = files.as_array().into_iter().flatten().filter_map(|x| x.get("filename").cloned()).collect();
        prs.push(json!({
            "number": n,
            "title": p.get("title"),
            "url": p.get("html_url"),
            "head": head,
            "body": clip(p.get("body").and_then(Value::as_str).unwrap_or_default(), 1500),
            "files": files,
        }));
        if prs.len() >= limit {
            break;
        }
    }
    let numbers: Vec<Value> = prs.iter().map(|p| p["number"].clone()).collect();
    ctx.log("system", format!("{} open PR(s) on {prefix}*", prs.len()));
    Ok(json!({ "prs": prs, "numbers": numbers }))
}
