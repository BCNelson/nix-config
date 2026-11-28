//! Direct LLM steps through genai (native protocols per provider).
//!
//! `provider` is `<connection>/<model>` or a list of them (tried in order:
//! a fallback chain such as `[ollama/qwen3, anthropic/claude-haiku-5-5]`).
//! Connection kinds: anthropic, openai, gemini, ollama, openrouter,
//! openai_compat (any OpenAI-compatible endpoint, e.g. cli-proxy-api).
//!
//! llm.complete {provider, prompt, system?, temperature?, max_tokens?} -> {text, model}
//! llm.extract  {provider, prompt, schema, system?}                     -> {value, model}
//! llm.classify {provider, input, labels, instructions?}                -> {label, model}

use genai::adapter::AdapterKind;
use genai::chat::{ChatMessage, ChatOptions, ChatRequest};
use genai::resolver::{AuthData, Endpoint, ServiceTargetResolver};
use genai::{Client, ModelIden, ServiceTarget};
use serde_json::{Value, json};

use crate::ctx::{StepCtx, StepError, StepResult, str_field};

fn adapter_for(kind: &str) -> Result<AdapterKind, StepError> {
    Ok(match kind {
        "anthropic" => AdapterKind::Anthropic,
        "openai" | "openai_compat" => AdapterKind::OpenAI,
        "gemini" => AdapterKind::Gemini,
        "ollama" => AdapterKind::Ollama,
        "openrouter" => AdapterKind::OpenRouter,
        other => return Err(StepError::fatal(format!("connection kind `{other}` is not an LLM provider"))),
    })
}

fn default_endpoint(kind: &str) -> Option<&'static str> {
    match kind {
        "anthropic" => Some("https://api.anthropic.com/v1/"),
        "openai" => Some("https://api.openai.com/v1/"),
        "gemini" => Some("https://generativelanguage.googleapis.com/v1beta/"),
        "ollama" => Some("http://127.0.0.1:11434/"),
        "openrouter" => Some("https://openrouter.ai/api/v1/"),
        _ => None,
    }
}

struct Target {
    label: String,
    client: Client,
    model: String,
}

fn target(ctx: &StepCtx, spec: &str) -> Result<Target, StepError> {
    let (conn_name, model) = spec.split_once('/').ok_or_else(|| StepError::fatal(format!("provider `{spec}` must be <connection>/<model>")))?;
    let conn = ctx.config().connection(conn_name).map_err(StepError::fatal)?.clone();
    let adapter = adapter_for(&conn.kind)?;
    let mut url = conn
        .url
        .clone()
        .or_else(|| default_endpoint(&conn.kind).map(str::to_owned))
        .ok_or_else(|| StepError::fatal(format!("connection `{conn_name}` needs a url")))?;
    if !url.ends_with('/') {
        url.push('/');
    }
    let key = conn.secret().map_err(|e| StepError::fatal(format!("reading key for `{conn_name}`: {e}")))?.unwrap_or_default();
    let model_name = model.to_owned();
    let resolver = ServiceTargetResolver::from_resolver_fn(move |_t: ServiceTarget| -> Result<ServiceTarget, genai::resolver::Error> {
        Ok(ServiceTarget {
            endpoint: Endpoint::from_owned(url.clone()),
            auth: AuthData::from_single(key.clone()),
            model: ModelIden::new(adapter, model_name.clone()),
        })
    });
    let client = Client::builder().with_service_target_resolver(resolver).build().map_err(|e| StepError::fatal(e.to_string()))?;
    Ok(Target { label: spec.to_owned(), client, model: model.to_owned() })
}

fn providers(input: &Value) -> Result<Vec<String>, StepError> {
    match input.get("provider") {
        Some(Value::String(s)) => Ok(vec![s.clone()]),
        Some(Value::Array(a)) => Ok(a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect()),
        _ => Err(StepError::fatal("missing `provider` (<connection>/<model> or a list)")),
    }
}

/// Run a chat against the provider chain; returns (text, provider label).
async fn chat(ctx: &StepCtx, input: &Value, req: ChatRequest) -> Result<(String, String), StepError> {
    let mut opts = ChatOptions::default().with_normalize_reasoning_content(true);
    if let Some(t) = input.get("temperature").and_then(Value::as_f64) {
        opts = opts.with_temperature(t);
    }
    if let Some(m) = input.get("max_tokens").and_then(Value::as_u64) {
        opts = opts.with_max_tokens(m as u32);
    }
    let mut errors = Vec::new();
    for p in providers(input)? {
        let t = match target(ctx, &p) {
            Ok(t) => t,
            Err(e) => {
                errors.push(format!("{p}: {}", e.message));
                continue;
            }
        };
        ctx.log("system", format!("llm: asking {}", t.label));
        match t.client.exec_chat(&t.model, req.clone(), Some(&opts)).await {
            Ok(res) => {
                let u = &res.usage;
                ctx.log(
                    "system",
                    format!("llm: {} answered (tokens in {:?}, out {:?})", t.label, u.prompt_tokens, u.completion_tokens),
                );
                let text = res.into_first_text().unwrap_or_default();
                return Ok((text, t.label));
            }
            Err(e) => {
                ctx.log("system", format!("llm: {} failed: {e}", t.label));
                errors.push(format!("{p}: {e}"));
            }
        }
    }
    Err(StepError::retryable(format!("every provider failed: {}", errors.join("; "))))
}

/// The first JSON object or array in a model reply (tolerates code fences
/// and chatter around it).
fn extract_json(text: &str) -> Option<Value> {
    if let Ok(v) = serde_json::from_str(text.trim()) {
        return Some(v);
    }
    let start = text.find(['{', '['])?;
    for end in (start + 1..=text.len()).rev() {
        if text.is_char_boundary(end)
            && let Ok(v) = serde_json::from_str::<Value>(&text[start..end])
        {
            return Some(v);
        }
    }
    None
}

/// Minimal schema check: object `required` keys present, `enum` respected
/// at the top level of properties. Enough to catch a model ignoring the
/// shape; full JSON Schema validation is out of scope.
fn check_schema(v: &Value, schema: &Value) -> Result<(), String> {
    if let Some(req) = schema.get("required").and_then(Value::as_array) {
        for k in req.iter().filter_map(Value::as_str) {
            if v.get(k).is_none() {
                return Err(format!("missing required field `{k}`"));
            }
        }
    }
    if let Some(props) = schema.get("properties").and_then(Value::as_object) {
        for (k, p) in props {
            if let (Some(val), Some(allowed)) = (v.get(k), p.get("enum").and_then(Value::as_array))
                && !allowed.contains(val)
            {
                return Err(format!("field `{k}` must be one of {allowed:?}"));
            }
        }
    }
    Ok(())
}

pub async fn run(ctx: &StepCtx, kind: &str, input: Value) -> StepResult {
    match kind {
        "llm.complete" => {
            let prompt = str_field(&input, "prompt")?;
            let mut req = ChatRequest::default().append_message(ChatMessage::user(prompt));
            if let Some(s) = input.get("system").and_then(Value::as_str) {
                req = req.with_system(s);
            }
            let (text, model) = chat(ctx, &input, req).await?;
            ctx.log("llm", text.clone());
            Ok(json!({ "text": text, "model": model }))
        }
        "llm.extract" => {
            let prompt = str_field(&input, "prompt")?;
            let schema = input.get("schema").cloned().ok_or_else(|| StepError::fatal("llm.extract needs `schema`"))?;
            let system = format!(
                "{}\nReply with only a JSON value matching this JSON Schema, no prose:\n{schema}",
                input.get("system").and_then(Value::as_str).unwrap_or("You extract structured data.")
            );
            let mut req = ChatRequest::default().with_system(system).append_message(ChatMessage::user(prompt));
            for attempt in 0..3 {
                let (text, model) = chat(ctx, &input, req.clone()).await?;
                match extract_json(&text).ok_or_else(|| "reply was not JSON".to_owned()).and_then(|v| check_schema(&v, &schema).map(|()| v)) {
                    Ok(v) => return Ok(json!({ "value": v, "model": model })),
                    Err(e) if attempt < 2 => {
                        ctx.log("system", format!("llm.extract: {e}; asking again"));
                        req = req
                            .append_message(ChatMessage::assistant(text))
                            .append_message(ChatMessage::user(format!("That did not validate ({e}). Reply with only the corrected JSON.")));
                    }
                    Err(e) => return Err(StepError::retryable(format!("model output did not match the schema: {e}"))),
                }
            }
            unreachable!()
        }
        "llm.classify" => {
            let text = str_field(&input, "input")?;
            let labels: Vec<String> = input
                .get("labels")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
                .filter(|l: &Vec<String>| !l.is_empty())
                .ok_or_else(|| StepError::fatal("llm.classify needs a non-empty `labels` list"))?;
            let system = format!(
                "{}\nAnswer with exactly one of these labels and nothing else: {}",
                input.get("instructions").and_then(Value::as_str).unwrap_or("Classify the input."),
                labels.join(", ")
            );
            let req = ChatRequest::default().with_system(system).append_message(ChatMessage::user(text));
            let (reply, model) = chat(ctx, &input, req).await?;
            let r = reply.trim().trim_matches(['"', '\'', '.', '`']).to_lowercase();
            // Exact match first, then the first label the reply mentions.
            let label = labels
                .iter()
                .find(|l| l.to_lowercase() == r)
                .or_else(|| labels.iter().find(|l| r.contains(&l.to_lowercase())))
                .cloned()
                .unwrap_or_else(|| labels.last().cloned().expect("non-empty"));
            Ok(json!({ "label": label, "raw": reply, "model": model }))
        }
        _ => unreachable!(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_extraction() {
        assert_eq!(extract_json("```json\n{\"a\": 1}\n```"), Some(json!({"a": 1})));
        assert_eq!(extract_json("Sure! [1,2] done"), Some(json!([1, 2])));
        assert_eq!(extract_json("no json here"), None);
        let schema = json!({"required": ["a"], "properties": {"a": {"enum": [1, 2]}}});
        assert!(check_schema(&json!({"a": 1}), &schema).is_ok());
        assert!(check_schema(&json!({"a": 3}), &schema).is_err());
        assert!(check_schema(&json!({}), &schema).is_err());
    }
}
