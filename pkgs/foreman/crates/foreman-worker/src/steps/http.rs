//! `http.request` and `notify.ntfy`.

use serde_json::{Value, json};

use crate::ctx::{StepCtx, StepError, StepResult, str_field};

pub(crate) fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .user_agent(concat!("foreman/", env!("CARGO_PKG_VERSION")))
        .timeout(std::time::Duration::from_secs(120))
        .build()
        .expect("http client")
}

/// with: {url | path (relative to connection.url), method, headers, json, body,
///        connection, expect: [status...]}
/// output: {status, json | body}
pub async fn request(ctx: &StepCtx, input: Value) -> StepResult {
    let conn = match input.get("connection").and_then(Value::as_str) {
        Some(name) => Some(ctx.config().connection(name).map_err(StepError::fatal)?.clone()),
        None => None,
    };
    let url = match (input.get("url").and_then(Value::as_str), input.get("path").and_then(Value::as_str), &conn) {
        (Some(u), _, _) => u.to_owned(),
        (None, Some(p), Some(c)) => format!("{}/{}", c.url.as_deref().unwrap_or_default().trim_end_matches('/'), p.trim_start_matches('/')),
        _ => return Err(StepError::fatal("http.request needs `url` (or `path` with a `connection`)")),
    };
    let method = input.get("method").and_then(Value::as_str).unwrap_or("GET").to_uppercase();
    let method = reqwest::Method::from_bytes(method.as_bytes()).map_err(|e| StepError::fatal(e.to_string()))?;
    let mut req = client().request(method.clone(), &url);
    if let Some(c) = &conn {
        for (k, v) in &c.headers {
            req = req.header(k, v);
        }
        if let Some(secret) = c.secret().map_err(|e| StepError::fatal(format!("reading connection secret: {e}")))? {
            req = req.bearer_auth(secret);
        }
    }
    if let Some(h) = input.get("headers").and_then(Value::as_object) {
        for (k, v) in h {
            req = req.header(k, v.as_str().map_or_else(|| v.to_string(), str::to_owned));
        }
    }
    if let Some(j) = input.get("json") {
        req = req.json(j);
    } else if let Some(b) = input.get("body").and_then(Value::as_str) {
        req = req.body(b.to_owned());
    }
    ctx.log("system", format!("{method} {url}"));
    let resp = req.send().await.map_err(|e| StepError::retryable(format!("request failed: {e}")))?;
    let status = resp.status().as_u16();
    let text = resp.text().await.unwrap_or_default();
    let body = serde_json::from_str::<Value>(&text).map_or_else(|_| json!({ "status": status, "body": text }), |j| json!({ "status": status, "json": j }));
    let expected: Vec<u64> = input.get("expect").and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_u64).collect()).unwrap_or_default();
    let ok = if expected.is_empty() { (200..300).contains(&status) } else { expected.contains(&u64::from(status)) };
    if !ok {
        // 5xx and 429 are worth retrying; other 4xx are not.
        let retryable = status >= 500 || status == 429;
        let e = StepError { message: format!("HTTP {status} from {url}"), retryable, data: Some(body), suspend_until: None };
        return Err(e);
    }
    Ok(body)
}

/// with: {message, title, priority, tags, click, connection, topic}
pub async fn ntfy(ctx: &StepCtx, input: Value) -> StepResult {
    let message = str_field(&input, "message")?;
    let (_, conn) = ctx.connection(&input, "connection", "ntfy")?;
    let base = conn.url.clone().ok_or_else(|| StepError::fatal("ntfy connection has no url"))?;
    // The connection URL is either a topic URL or a server URL plus `topic`.
    let (server, topic) = match input.get("topic").and_then(Value::as_str) {
        Some(t) => (base.trim_end_matches('/').to_owned(), t.to_owned()),
        None => {
            let (s, t) = base.trim_end_matches('/').rsplit_once('/').ok_or_else(|| StepError::fatal("ntfy url has no topic"))?;
            (s.to_owned(), t.to_owned())
        }
    };
    let body = json!({
        "topic": topic,
        "message": message,
        "title": input.get("title"),
        "priority": input.get("priority"),
        "tags": input.get("tags"),
        "click": input.get("click"),
    });
    let mut req = client().post(&server).json(&body);
    if let Some(secret) = conn.secret().map_err(|e| StepError::fatal(format!("reading ntfy token: {e}")))? {
        req = req.bearer_auth(secret);
    }
    let resp = req.send().await.map_err(|e| StepError::retryable(format!("ntfy: {e}")))?;
    let status = resp.status();
    if !status.is_success() {
        return Err(StepError::retryable(format!("ntfy returned {status}")));
    }
    Ok(json!({ "sent": true, "topic": topic }))
}
