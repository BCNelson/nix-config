//! `git.checkout` and `git.commit_push`, run inside the step's environment
//! so they work the same on the host and in containers. Credentials go in
//! through GIT_CONFIG_* env vars (never argv, never .git/config).
//!
//! git.checkout {repo: owner/name | URL, ref: main, branch?, fresh?, dir: repo, connection?, depth?}
//!   -> {path, sha, branch, restored}
//!   With `branch`: an existing local branch (a retry on the same worker)
//!   wins, then the remote branch (work pushed by an earlier attempt), else
//!   a new branch from `ref`. `fresh: true` skips the remote branch: a
//!   reused branch name that each run rebuilds from `ref` (push it with
//!   `force`).
//! git.commit_push {dir: repo, message, branch?, base: main, paths?, force?, connection?, author_name?, author_email?}
//!   -> {sha, changed, files, branch}
//!   `force: true` replaces the remote branch (for a `fresh` checkout).

use std::collections::BTreeMap;

use base64::Engine;
use serde_json::{Value, json};

use crate::ctx::{StepCtx, StepError, StepResult, str_field};
use crate::sandbox::{self, Spec};
use crate::steps::shell::environment_of;

async fn auth_env(ctx: &StepCtx, input: &Value) -> Result<(BTreeMap<String, String>, Option<String>), StepError> {
    let mut vars = BTreeMap::new();
    let conn = match input.get("connection").and_then(Value::as_str) {
        Some(n) => Some(ctx.config().connection(n).map_err(StepError::fatal)?.clone()),
        None => ctx
            .config()
            .connection_of_kind("forgejo")
            .or_else(|| ctx.config().connection_of_kind("github"))
            .map(|(_, c)| c.clone()),
    };
    let base_url = conn.as_ref().and_then(|c| c.url.clone());
    let header = match &conn {
        // Authorized Integration: a fresh JWT, presented the way git
        // credentials are (Basic, the JWT as the password).
        Some(c) if c.audience.is_some() => {
            let jwt = ctx.forge_jwt(c.audience.as_deref().unwrap_or_default(), input).await?;
            Some(format!("Authorization: Basic {}", base64::engine::general_purpose::STANDARD.encode(format!("foreman:{jwt}"))))
        }
        Some(c) => c
            .secret()
            .map_err(|e| StepError::fatal(format!("reading git token: {e}")))?
            .map(|token| format!("Authorization: Basic {}", base64::engine::general_purpose::STANDARD.encode(format!("foreman:{token}")))),
        None => None,
    };
    if let Some(h) = header {
        vars.insert("GIT_CONFIG_COUNT".into(), "1".into());
        vars.insert("GIT_CONFIG_KEY_0".into(), "http.extraHeader".into());
        vars.insert("GIT_CONFIG_VALUE_0".into(), h);
    }
    vars.insert("GIT_TERMINAL_PROMPT".into(), "0".into());
    Ok((vars, base_url))
}

fn parse_kv(out: &str) -> serde_json::Map<String, Value> {
    out.lines()
        .filter_map(|l| l.split_once('='))
        .map(|(k, v)| (k.trim().to_owned(), json!(v.trim())))
        .collect()
}

async fn script(ctx: &StepCtx, input: &Value, vars: BTreeMap<String, String>, body: &str) -> Result<serde_json::Map<String, Value>, StepError> {
    let env_name = environment_of(ctx, input);
    let spec = Spec {
        env_name: &env_name,
        argv: vec!["bash".into(), "-euo".into(), "pipefail".into(), "-c".into(), body.to_owned()],
        vars,
        stdin: None,
        log_stdout: true,
    };
    let out = sandbox::run(ctx, spec, |_| {}).await?;
    if out.code != 0 {
        return Err(StepError::retryable(format!("git failed (exit {}): {}", out.code, out.tail(15))));
    }
    Ok(parse_kv(&out.stdout_text()))
}

pub async fn checkout(ctx: &StepCtx, input: Value) -> StepResult {
    let repo = str_field(&input, "repo")?;
    let (mut vars, base) = auth_env(ctx, &input).await?;
    let url = if repo.contains("://") {
        repo.to_owned()
    } else {
        let base = base.ok_or_else(|| StepError::fatal("git.checkout: `repo` is not a URL and no forge connection has a url"))?;
        format!("{}/{}.git", base.trim_end_matches('/'), repo.trim_end_matches(".git"))
    };
    vars.insert("FM_URL".into(), url);
    vars.insert("FM_REF".into(), input.get("ref").and_then(Value::as_str).unwrap_or("main").into());
    vars.insert("FM_BRANCH".into(), input.get("branch").and_then(Value::as_str).unwrap_or_default().into());
    vars.insert("FM_DIR".into(), input.get("dir").and_then(Value::as_str).unwrap_or("repo").into());
    vars.insert("FM_DEPTH".into(), input.get("depth").and_then(Value::as_u64).map(|d| d.to_string()).unwrap_or_default());
    vars.insert("FM_FRESH".into(), input.get("fresh").and_then(Value::as_bool).unwrap_or(false).to_string());
    let body = r#"
if [ ! -d "$FM_DIR/.git" ]; then
  if [ -n "$FM_DEPTH" ]; then git clone -q --depth "$FM_DEPTH" --no-single-branch "$FM_URL" "$FM_DIR"; else git clone -q "$FM_URL" "$FM_DIR"; fi
fi
cd "$FM_DIR"
git fetch -q origin "+refs/heads/$FM_REF:refs/remotes/origin/$FM_REF"
restored=false
if [ -n "$FM_BRANCH" ]; then
  if git rev-parse -q --verify "refs/heads/$FM_BRANCH" >/dev/null; then
    git checkout -q "$FM_BRANCH"; restored=local
  elif [ "$FM_FRESH" != true ] && git fetch -q origin "+refs/heads/$FM_BRANCH:refs/remotes/origin/$FM_BRANCH" 2>/dev/null; then
    git checkout -q -B "$FM_BRANCH" "origin/$FM_BRANCH"; restored=remote
  else
    git checkout -q -B "$FM_BRANCH" "origin/$FM_REF"
  fi
else
  git checkout -q -B "$FM_REF" "origin/$FM_REF"
fi
echo "sha=$(git rev-parse HEAD)"
echo "branch=$(git rev-parse --abbrev-ref HEAD)"
echo "restored=$restored"
echo "path=$FM_DIR"
"#;
    Ok(Value::Object(script(ctx, &input, vars, body).await?))
}

pub async fn commit_push(ctx: &StepCtx, input: Value) -> StepResult {
    let message = str_field(&input, "message")?;
    let (mut vars, _) = auth_env(ctx, &input).await?;
    vars.insert("FM_DIR".into(), input.get("dir").and_then(Value::as_str).unwrap_or("repo").into());
    vars.insert("FM_MSG".into(), message.into());
    vars.insert("FM_BRANCH".into(), input.get("branch").and_then(Value::as_str).unwrap_or_default().into());
    vars.insert("FM_BASE".into(), input.get("base").and_then(Value::as_str).unwrap_or("main").into());
    vars.insert("FM_FORCE".into(), if input.get("force").and_then(Value::as_bool).unwrap_or(false) { "--force".into() } else { String::new() });
    vars.insert("GIT_AUTHOR_NAME".into(), input.get("author_name").and_then(Value::as_str).unwrap_or("foreman").into());
    vars.insert("GIT_AUTHOR_EMAIL".into(), input.get("author_email").and_then(Value::as_str).unwrap_or("foreman@localhost").into());
    vars.insert("GIT_COMMITTER_NAME".into(), vars["GIT_AUTHOR_NAME"].clone());
    vars.insert("GIT_COMMITTER_EMAIL".into(), vars["GIT_AUTHOR_EMAIL"].clone());
    let paths: Vec<String> = input
        .get("paths")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(crate::steps::shell::shell_quote)).collect())
        .unwrap_or_default();
    let add = if paths.is_empty() { "git add -A".to_owned() } else { format!("git add -A -- {}", paths.join(" ")) };
    let body = format!(
        r#"
cd "$FM_DIR"
[ -n "$FM_BRANCH" ] || FM_BRANCH=$(git rev-parse --abbrev-ref HEAD)
{add}
changed=false
if ! git diff --cached --quiet; then git commit -q -m "$FM_MSG"; changed=true; fi
git push -q $FM_FORCE origin "HEAD:refs/heads/$FM_BRANCH"
echo "sha=$(git rev-parse HEAD)"
echo "changed=$changed"
echo "branch=$FM_BRANCH"
git fetch -q origin "+refs/heads/$FM_BASE:refs/remotes/origin/$FM_BASE" || true
echo "files=$(git diff --name-only "origin/$FM_BASE...HEAD" 2>/dev/null | paste -sd, -)"
"#
    );
    let mut out = script(ctx, &input, vars, &body).await?;
    let files: Vec<Value> = out
        .get("files")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .split(',')
        .filter(|s| !s.is_empty())
        .map(|s| json!(s))
        .collect();
    out.insert("files".into(), Value::Array(files));
    let changed = out.get("changed").and_then(Value::as_str) == Some("true");
    out.insert("changed".into(), json!(changed));
    Ok(Value::Object(out))
}
