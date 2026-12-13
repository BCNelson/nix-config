//! The librarian: an LLM that answers questions (`ask`) and records facts
//! (`remember`) by writing SDK code in the sandbox.
//!
//! It is only ever invoked by those two tools. Every other MCP tool works on
//! the graph directly, so agents that know what they want never pay for a
//! model call.
//!
//! The model is reached through an OpenAI-compatible chat endpoint (Bifrost on
//! romeo). Small local models sometimes answer with a fenced code block instead
//! of a tool call; that is treated as a run_code call.

use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Map, Value, json};
use uuid::Uuid;

use crate::app::App;
use crate::changeset::{self, Meta};

#[derive(Clone)]
pub struct Llm {
    http: reqwest::Client,
    pub url: String,
    key: Option<String>,
    pub model: String,
    extra: Map<String, Value>,
    pub max_steps: usize,
}

impl Llm {
    pub fn new(url: String, key: Option<String>, model: String, extra: Map<String, Value>, max_steps: usize) -> Self {
        let http = reqwest::Client::builder().timeout(Duration::from_secs(300)).build().expect("reqwest client");
        Self { http, url: url.trim_end_matches('/').to_owned(), key, model, extra, max_steps }
    }

    async fn chat(&self, messages: &[Value], tools: &[Value]) -> Result<Value> {
        let mut body = json!({
            "model": self.model,
            "messages": messages,
            "tools": tools,
            "tool_choice": "auto",
            "temperature": 0.2,
        });
        for (k, v) in &self.extra {
            body[k] = v.clone();
        }
        let mut req = self.http.post(format!("{}/v1/chat/completions", self.url)).json(&body);
        if let Some(k) = &self.key {
            req = req.bearer_auth(k);
        }
        let resp = req.send().await.context("LLM endpoint unreachable")?;
        let status = resp.status();
        let v: Value = resp.json().await.context("LLM: bad response")?;
        if !status.is_success() {
            bail!("LLM {status}: {}", v.get("error").map(|e| e.to_string()).unwrap_or_default());
        }
        v.pointer("/choices/0/message").cloned().ok_or_else(|| anyhow!("LLM: no message in response"))
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Ask,
    Remember,
}

fn tools(mode: Mode) -> Vec<Value> {
    let mut t = vec![json!({
        "type": "function",
        "function": {
            "name": "run_code",
            "description": "Run a TypeScript function body against the almanac SDK (`kb`, `session` in scope). Returns the returned value, logs, or an error.",
            "parameters": {
                "type": "object",
                "properties": { "code": { "type": "string", "description": "Function body; use `return` for the result." } },
                "required": ["code"]
            }
        }
    })];
    if mode == Mode::Remember {
        t.push(json!({
            "type": "function",
            "function": {
                "name": "commit",
                "description": "Write the proposed changes to the graph. Call after kb.preview() shows ok with the changes you intend.",
                "parameters": { "type": "object", "properties": {} }
            }
        }));
        t.push(json!({
            "type": "function",
            "function": {
                "name": "discard",
                "description": "Throw away all proposed changes and start over.",
                "parameters": { "type": "object", "properties": {} }
            }
        }));
    }
    t
}

fn system_prompt(cat_outline: &str, mode: Mode) -> String {
    let mode_text = match mode {
        Mode::Ask => "Your task: answer the user's question from the graph. You cannot write to the graph in this mode.",
        Mode::Remember => {
            "Your task: record what the user tells you. Find existing nodes with kb.resolve before creating anything; update a \
             node instead of creating a duplicate. Use the catalog's types and fields; log things that happened as events. Queue \
             changes with kb.propose.*, check them with kb.preview(), then call `commit`. If it is genuinely unclear which node \
             is meant, or what to record, do not commit: reply starting with \"QUESTION:\" and ask. After committing, reply with \
             a one-line summary of what was recorded."
        }
    };
    include_str!("../sdk/librarian.md")
        .replace("{{DATE}}", &chrono::Utc::now().format("%Y-%m-%d (%A)").to_string())
        .replace("{{CATALOG}}", cat_outline)
        .replace("{{MODE}}", mode_text)
}

/// A ```ts / ```typescript / ```js block in a plain reply.
fn fenced_code(text: &str) -> Option<String> {
    let start = text.find("```")?;
    let after = &text[start + 3..];
    let nl = after.find('\n')?;
    let lang = after[..nl].trim();
    if !["ts", "typescript", "js", "javascript", ""].contains(&lang) {
        return None;
    }
    let body = &after[nl + 1..];
    let end = body.find("```")?;
    Some(body[..end].trim().to_owned())
}

fn clip(v: &Value, max: usize) -> String {
    let s = v.to_string();
    if s.len() <= max { s } else { format!("{}… (truncated, {} bytes total; return less)", &s[..s.floor_char_boundary(max)], s.len()) }
}

pub async fn run(app: &App, mode: Mode, input: &str, context: Option<&str>, actor: &str) -> Result<Value> {
    let llm = app.llm.as_ref().ok_or_else(|| anyhow!("the librarian is not configured (ALMANAC_LLM_URL/MODEL); use the direct tools"))?;
    let run_id = Uuid::now_v7();
    let kind = if mode == Mode::Ask { "ask" } else { "remember" };
    sqlx::query("INSERT INTO runs (id, kind, input, model, actor) VALUES ($1, $2, $3, $4, $5)")
        .bind(run_id)
        .bind(kind)
        .bind(input)
        .bind(&llm.model)
        .bind(actor)
        .execute(&app.pool)
        .await?;
    let session = app.sandbox.session(None).await?;
    let session_id = session.lock().await.id.clone();
    let result = drive(app, llm, mode, input, context, actor, run_id, &session).await;
    app.sandbox.drop_session(&session_id).await;
    let (status, output, steps) = match result {
        Ok((out, steps)) => (out.get("status").and_then(Value::as_str).unwrap_or("answered").to_owned(), out, steps),
        Err((e, steps)) => ("failed".to_owned(), json!({"status": "failed", "error": format!("{e:#}")}), steps),
    };
    let mut output = output;
    output["run_id"] = json!(run_id);
    sqlx::query("UPDATE runs SET output = $2, steps = $3, status = $4, finished_at = now() WHERE id = $1")
        .bind(run_id)
        .bind(&output)
        .bind(Value::Array(steps))
        .bind(&status)
        .execute(&app.pool)
        .await?;
    Ok(output)
}

#[allow(clippy::too_many_arguments)]
async fn drive(
    app: &App,
    llm: &Llm,
    mode: Mode,
    input: &str,
    context: Option<&str>,
    actor: &str,
    run_id: Uuid,
    session: &std::sync::Arc<tokio::sync::Mutex<crate::sandbox::Session>>,
) -> Result<(Value, Vec<Value>), (anyhow::Error, Vec<Value>)> {
    let cat = app.catalog().await;
    let mut messages = vec![json!({"role": "system", "content": system_prompt(&cat.outline(), mode)})];
    let user = match context {
        Some(c) if !c.trim().is_empty() => format!("{input}\n\n(Context from the calling agent: {c})"),
        _ => input.to_owned(),
    };
    messages.push(json!({"role": "user", "content": user}));
    let tools = tools(mode);
    let mut steps: Vec<Value> = Vec::new();
    let mut committed: Option<Value> = None;
    let librarian_actor = format!("librarian({actor})");
    for _ in 0..llm.max_steps {
        let msg = match llm.chat(&messages, &tools).await {
            Ok(m) => m,
            Err(e) => return Err((e, steps)),
        };
        let content = msg.get("content").and_then(Value::as_str).unwrap_or_default().to_owned();
        let mut calls: Vec<(String, String, Value)> = msg
            .get("tool_calls")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .map(|c| {
                        let id = c.get("id").and_then(Value::as_str).unwrap_or("call").to_owned();
                        let name = c.pointer("/function/name").and_then(Value::as_str).unwrap_or_default().to_owned();
                        let args = c.pointer("/function/arguments").map(|a| match a {
                            Value::String(s) => serde_json::from_str(s).unwrap_or(json!({})),
                            other => other.clone(),
                        });
                        (id, name, args.unwrap_or(json!({})))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let mut assistant = json!({"role": "assistant", "content": content});
        if let Some(tc) = msg.get("tool_calls") {
            assistant["tool_calls"] = tc.clone();
        }
        if calls.is_empty()
            && let Some(code) = fenced_code(&content)
        {
            // Treat a bare code block as a run_code call, and say so.
            calls.push(("fenced".into(), "run_code".into(), json!({"code": code})));
        }
        messages.push(assistant);
        if calls.is_empty() {
            let consulted = session.lock().await.consulted.iter().take(30).cloned().collect::<Vec<_>>();
            let status = if mode == Mode::Ask {
                "answered"
            } else if content.trim_start().starts_with("QUESTION:") {
                "needs_clarification"
            } else if committed.is_some() {
                "committed"
            } else {
                "no_changes"
            };
            let mut out = json!({"status": status, "answer": content.trim(), "consulted": consulted, "steps": steps.len()});
            if let Some(c) = committed {
                out["committed"] = c;
            }
            let pending = session.lock().await.changeset.len();
            if mode == Mode::Remember && pending > 0 {
                out["uncommitted_changes"] = json!(pending);
            }
            return Ok((out, steps));
        }
        for (id, name, args) in calls {
            let result = match name.as_str() {
                "run_code" => {
                    let code = args.get("code").and_then(Value::as_str).unwrap_or_default();
                    let r = app.sandbox.run(app, session, code, true, &librarian_actor).await;
                    let v = match r {
                        Ok(o) => serde_json::to_value(o).unwrap_or(json!({})),
                        Err(e) => json!({"ok": false, "error": format!("{e:#}")}),
                    };
                    steps.push(json!({"tool": "run_code", "code": code, "result": clip(&v, 4000)}));
                    v
                }
                "commit" if mode == Mode::Remember => {
                    let ops = session.lock().await.changeset.clone();
                    let r = changeset::apply(&app.pool, &*app.catalog().await, &ops, Meta { actor: &librarian_actor, reason: input, run_id: Some(run_id) }, false).await;
                    let v = match r {
                        Ok(o) => {
                            if o.committed {
                                session.lock().await.changeset.clear();
                                committed = Some(json!({"changes": o.changes, "created": o.created, "warnings": o.warnings, "changeset_id": o.changeset_id}));
                            }
                            serde_json::to_value(o).unwrap_or(json!({}))
                        }
                        Err(e) => json!({"ok": false, "error": format!("{e:#}")}),
                    };
                    steps.push(json!({"tool": "commit", "result": clip(&v, 4000)}));
                    v
                }
                "discard" if mode == Mode::Remember => {
                    session.lock().await.changeset.clear();
                    steps.push(json!({"tool": "discard"}));
                    json!({"ok": true})
                }
                other => json!({"ok": false, "error": format!("unknown tool `{other}`")}),
            };
            if id == "fenced" {
                messages.push(json!({"role": "user", "content": format!("(Your code block was run as run_code.) Result: {}", clip(&result, 6000))}));
            } else {
                messages.push(json!({"role": "tool", "tool_call_id": id, "content": clip(&result, 6000)}));
            }
        }
    }
    Err((anyhow!("the librarian did not finish within {} steps", llm.max_steps), steps))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fenced_blocks_are_found() {
        assert_eq!(fenced_code("Let me look.\n```ts\nreturn 1;\n```\n").as_deref(), Some("return 1;"));
        assert_eq!(fenced_code("```python\nprint(1)\n```"), None);
        assert_eq!(fenced_code("no code"), None);
    }
}
