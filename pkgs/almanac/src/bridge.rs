//! `almanac bridge`: a stdio MCP server that forwards to almanac's HTTP
//! endpoint with the bearer token from a file. This lets any stdio-capable
//! agent (and the local MCP gateway) use almanac without putting the token in
//! its configuration.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use futures::StreamExt;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, RwLock};

struct Shared {
    http: reqwest::Client,
    url: String,
    token: Option<String>,
    session: RwLock<Option<String>>,
    protocol: RwLock<Option<String>>,
    out: Mutex<tokio::io::Stdout>,
}

async fn emit(sh: &Shared, v: &str) {
    let mut out = sh.out.lock().await;
    let _ = out.write_all(v.as_bytes()).await;
    let _ = out.write_all(b"\n").await;
    let _ = out.flush().await;
}

async fn error_reply(sh: &Shared, id: &Value, msg: String) {
    if id.is_null() {
        eprintln!("almanac bridge: {msg}");
        return;
    }
    emit(sh, &json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32603, "message": msg}}).to_string()).await;
}

async fn forward(sh: Arc<Shared>, line: String) {
    let msg: Value = match serde_json::from_str(&line) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("almanac bridge: ignoring non-JSON input: {e}");
            return;
        }
    };
    let id = msg.get("id").cloned().unwrap_or(Value::Null);
    let is_init = msg.get("method").and_then(Value::as_str) == Some("initialize");
    let mut req = sh
        .http
        .post(&sh.url)
        .header("content-type", "application/json")
        .header("accept", "application/json, text/event-stream")
        .body(line);
    if let Some(t) = &sh.token {
        req = req.bearer_auth(t);
    }
    if let Some(s) = sh.session.read().await.as_ref() {
        req = req.header("mcp-session-id", s);
    }
    if let Some(p) = sh.protocol.read().await.as_ref() {
        req = req.header("mcp-protocol-version", p);
    }
    let resp = match req.send().await {
        Ok(r) => r,
        Err(e) => return error_reply(&sh, &id, format!("almanac unreachable: {e}")).await,
    };
    if let Some(s) = resp.headers().get("mcp-session-id").and_then(|v| v.to_str().ok()) {
        *sh.session.write().await = Some(s.to_owned());
    }
    let status = resp.status();
    if status == reqwest::StatusCode::ACCEPTED {
        return;
    }
    if !status.is_success() {
        let body = resp.text().await.unwrap_or_default();
        if status == reqwest::StatusCode::NOT_FOUND && sh.session.read().await.is_some() {
            // The server restarted and forgot the session: start clean on the next initialize.
            *sh.session.write().await = None;
        }
        return error_reply(&sh, &id, format!("almanac returned {status}: {}", body.trim())).await;
    }
    let is_sse = resp.headers().get("content-type").and_then(|v| v.to_str().ok()).is_some_and(|c| c.starts_with("text/event-stream"));
    let handle = |data: &str| {
        let sh = sh.clone();
        let data = data.to_owned();
        async move {
            if data.trim().is_empty() {
                return;
            }
            if is_init
                && let Ok(v) = serde_json::from_str::<Value>(&data)
                && let Some(p) = v.pointer("/result/protocolVersion").and_then(Value::as_str)
            {
                *sh.protocol.write().await = Some(p.to_owned());
            }
            emit(&sh, &data).await;
        }
    };
    if !is_sse {
        let body = resp.text().await.unwrap_or_default();
        handle(&body).await;
        return;
    }
    let mut stream = resp.bytes_stream();
    let mut buf = String::new();
    let mut data = String::new();
    while let Some(chunk) = stream.next().await {
        let Ok(chunk) = chunk else { break };
        buf.push_str(&String::from_utf8_lossy(&chunk));
        while let Some(nl) = buf.find('\n') {
            let line = buf[..nl].trim_end_matches('\r').to_owned();
            buf.drain(..=nl);
            if line.is_empty() {
                handle(&data).await;
                data.clear();
            } else if let Some(d) = line.strip_prefix("data:") {
                if !data.is_empty() {
                    data.push('\n');
                }
                data.push_str(d.strip_prefix(' ').unwrap_or(d));
            }
        }
    }
    handle(&data).await;
}

pub async fn run(url: String, token_file: Option<PathBuf>) -> Result<()> {
    let token = match token_file {
        Some(p) => Some(std::fs::read_to_string(&p).with_context(|| format!("reading {}", p.display()))?.trim().to_owned()),
        None => None,
    };
    let sh = Arc::new(Shared {
        // ask/remember run a model; give them time.
        http: reqwest::Client::builder().connect_timeout(Duration::from_secs(10)).timeout(Duration::from_secs(900)).build()?,
        url,
        token,
        session: RwLock::new(None),
        protocol: RwLock::new(None),
        out: Mutex::new(tokio::io::stdout()),
    });
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    let mut tasks = Vec::new();
    while let Some(line) = lines.next_line().await? {
        if line.trim().is_empty() {
            continue;
        }
        // Until the session exists (initialize), go one at a time; after
        // that, concurrently, so a slow `ask` does not block other calls.
        if sh.session.read().await.is_none() {
            forward(sh.clone(), line).await;
        } else {
            tasks.push(tokio::spawn(forward(sh.clone(), line)));
        }
        tasks.retain(|t| !t.is_finished());
    }
    for t in tasks {
        let _ = t.await;
    }
    if let Some(s) = sh.session.read().await.as_ref() {
        let mut req = sh.http.delete(&sh.url).header("mcp-session-id", s);
        if let Some(t) = &sh.token {
            req = req.bearer_auth(t);
        }
        let _ = req.send().await;
    }
    Ok(())
}
