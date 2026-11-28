//! `shell.run`: a bash command in the step's environment, in the workspace.
//!
//! with:
//!   cmd: string                    (required)
//!   environment: name              (default: worker.default_environment)
//!   env: {K: V}
//!   allow_failure: bool            (non-zero exit completes the step)
//!   parse: {name: "file:<path>" | "lines:<path>" | "json:<path>" | "tail:<N>"}
//!   stdin: string
//! output: {exit_code, stdout, tail, <parse names>...}

use std::collections::BTreeMap;

use serde_json::{Map, Value, json};

use crate::ctx::{StepCtx, StepError, StepResult, str_field};
use crate::sandbox::{self, Spec};

pub(crate) fn environment_of(ctx: &StepCtx, input: &Value) -> String {
    input
        .get("environment")
        .and_then(Value::as_str)
        .map_or_else(|| ctx.config().worker.default_environment.clone(), str::to_owned)
}

pub(crate) fn env_vars(input: &Value) -> BTreeMap<String, String> {
    input
        .get("env")
        .and_then(Value::as_object)
        .map(|m| m.iter().map(|(k, v)| (k.clone(), v.as_str().map_or_else(|| v.to_string(), str::to_owned))).collect())
        .unwrap_or_default()
}

pub async fn run(ctx: &StepCtx, input: Value) -> StepResult {
    let cmd = str_field(&input, "cmd")?;
    let env_name = environment_of(ctx, &input);
    let spec = Spec {
        env_name: &env_name,
        argv: vec!["bash".into(), "-o".into(), "pipefail".into(), "-c".into(), cmd.to_owned()],
        vars: env_vars(&input),
        stdin: input.get("stdin").and_then(Value::as_str).map(str::to_owned),
        log_stdout: true,
    };
    let out = sandbox::run(ctx, spec, |_| {}).await?;
    let mut result = Map::new();
    result.insert("exit_code".into(), json!(out.code));
    result.insert("stdout".into(), json!(out.stdout_text()));
    result.insert("tail".into(), json!(out.tail(200)));
    if let Some(parse) = input.get("parse").and_then(Value::as_object) {
        let ws = ctx.workspace().await?;
        for (name, how) in parse {
            let how = how.as_str().unwrap_or_default();
            let v = match how.split_once(':') {
                Some(("tail", n)) => json!(out.tail(n.parse().unwrap_or(200))),
                Some(("file", p)) => json!(tokio::fs::read_to_string(ws.join(p)).await.unwrap_or_default()),
                Some(("lines", p)) => json!(
                    tokio::fs::read_to_string(ws.join(p)).await.unwrap_or_default().lines().filter(|l| !l.trim().is_empty()).collect::<Vec<_>>()
                ),
                Some(("json", p)) => match tokio::fs::read_to_string(ws.join(p)).await {
                    Ok(s) => serde_json::from_str(&s).map_err(|e| StepError::fatal(format!("parse.{name}: {p} is not JSON: {e}")))?,
                    Err(_) => Value::Null,
                },
                _ => return Err(StepError::fatal(format!("parse.{name}: unknown spec `{how}` (tail:N, file:, lines:, json:)"))),
            };
            result.insert(name.clone(), v);
        }
    }
    let allow = input.get("allow_failure").and_then(Value::as_bool).unwrap_or(false);
    if out.code != 0 && !allow {
        return Err(StepError::retryable(format!("command exited {}", out.code)).with_data(Value::Object(result)));
    }
    Ok(Value::Object(result))
}

/// `nixcfg.wait`: `nixcfg wait <sha> --until <milestone>` in the environment.
pub async fn nixcfg_wait(ctx: &StepCtx, input: Value) -> StepResult {
    let sha = str_field(&input, "sha")?;
    let until = input.get("until").and_then(Value::as_str).unwrap_or("live");
    let mut hosts = String::new();
    for h in input.get("hosts").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str) {
        hosts.push_str(&format!(" --host {}", shell_quote(h)));
    }
    let cmd = format!("nixcfg wait {} --until {}{hosts}", shell_quote(sha), shell_quote(until));
    let mut i = input.clone();
    i["cmd"] = json!(cmd);
    i["parse"] = json!({ "summary": "tail:20" });
    run(ctx, i).await
}

pub(crate) fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}
