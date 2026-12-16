//! Forge reviews as approval answers.
//!
//! A `wait.approval` whose `with:` has a `forge:` block can also be answered
//! on the PR itself: the engine polls the PR and its reviews and resolves the
//! approval as if the form had been submitted.
//!
//! ```yaml
//! - id: approve
//!   kind: wait.approval
//!   with:
//!     form: {action: [merge, revise, close]}
//!     forge:
//!       url: https://git.bcnelson.dev     # Forgejo/Gitea API base
//!       repo: bcnelson/nix-config
//!       pr: "{{ steps.pr.output.number }}"
//!       approvers: [bcnelson]             # required: whose reviews count
//! ```
//!
//! What counts (the same rules as the pr-watch workflow):
//! - only reviews by `approvers`, on the PR's **current head commit**, not
//!   dismissed: a review of an earlier push says nothing about this one;
//! - the newest deciding review wins: Approve → `merge` (or `approve`),
//!   Request changes → `revise` (or `reject`) with the review body as `note`;
//! - the PR closed without merging → `close` (or `reject`);
//! - each mapping applies only if the action is one the form allows, and a PR
//!   someone merged by hand is left alone (merging it again would fail).
//!
//! The PR is read without credentials, so this works for public repos only.
//! The foreman UI and ntfy buttons keep working; whichever answers first wins.
//! A forge review skips the UI's fresh-login (`step_up`) check: Forgejo's
//! own login is what vouches for the reviewer.

use std::time::Duration;

use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::waits::{ResolveError, resolve_approval};

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Decision {
    pub action: String,
    pub note: String,
    pub by: String,
    pub review_url: Option<String>,
}

fn allowed_actions(spec: &Value) -> Vec<String> {
    spec.pointer("/form/action")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
        .unwrap_or_else(|| vec!["approve".into(), "reject".into()])
}

fn pick(allowed: &[String], prefs: &[&str]) -> Option<String> {
    prefs.iter().find(|p| allowed.iter().any(|a| a == *p)).map(|p| (*p).to_owned())
}

fn approvers(forge: &Value) -> Vec<String> {
    forge.get("approvers").and_then(Value::as_array).map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect()).unwrap_or_default()
}

/// What the PR's state says about the approval, if anything. `pr` and
/// `reviews` are the forge API's JSON (reviews oldest first).
pub(crate) fn decide(spec: &Value, pr: &Value, reviews: &[Value]) -> Option<Decision> {
    let forge = spec.get("forge")?;
    let approvers = approvers(forge);
    if approvers.is_empty() {
        return None;
    }
    let allowed = allowed_actions(spec);
    if pr.get("merged").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    if pr.get("state").and_then(Value::as_str) == Some("closed") {
        return Some(Decision {
            action: pick(&allowed, &["close", "reject"])?,
            note: "PR closed on the forge".into(),
            by: "forge:closed".into(),
            review_url: None,
        });
    }
    let head = pr.pointer("/head/sha").and_then(Value::as_str)?;
    let last = reviews.iter().rfind(|r| {
        let login = r.pointer("/user/login").and_then(Value::as_str).unwrap_or_default();
        approvers.iter().any(|a| a == login)
            && r.get("commit_id").and_then(Value::as_str) == Some(head)
            && r.get("dismissed").and_then(Value::as_bool) != Some(true)
            && matches!(r.get("state").and_then(Value::as_str), Some("APPROVED" | "REQUEST_CHANGES"))
    })?;
    let login = last.pointer("/user/login").and_then(Value::as_str).unwrap_or_default();
    let action = match last.get("state").and_then(Value::as_str) {
        Some("APPROVED") => pick(&allowed, &["merge", "approve"])?,
        _ => pick(&allowed, &["revise", "reject"])?,
    };
    Some(Decision {
        action,
        note: last.get("body").and_then(Value::as_str).unwrap_or_default().to_owned(),
        by: format!("forge:{login}"),
        review_url: last.get("html_url").and_then(Value::as_str).map(str::to_owned),
    })
}

fn pr_number(forge: &Value) -> Option<u64> {
    match forge.get("pr")? {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

async fn get_json(client: &reqwest::Client, url: &str) -> Result<Value, String> {
    let resp = client.get(url).header("accept", "application/json").send().await.map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("{url}: HTTP {}", resp.status()));
    }
    resp.json().await.map_err(|e| format!("{url}: {e}"))
}

async fn fetch(client: &reqwest::Client, forge: &Value) -> Result<(Value, Vec<Value>), String> {
    let base = forge.get("url").and_then(Value::as_str).ok_or("forge.url missing")?.trim_end_matches('/');
    let repo = forge.get("repo").and_then(Value::as_str).ok_or("forge.repo missing")?;
    let n = pr_number(forge).ok_or("forge.pr missing or not a number")?;
    let pr = get_json(client, &format!("{base}/api/v1/repos/{repo}/pulls/{n}")).await?;
    let mut reviews = Vec::new();
    for page in 1..=20 {
        let batch = get_json(client, &format!("{base}/api/v1/repos/{repo}/pulls/{n}/reviews?limit=50&page={page}")).await?;
        let batch = batch.as_array().cloned().unwrap_or_default();
        let done = batch.len() < 50;
        reviews.extend(batch);
        if done {
            break;
        }
    }
    Ok((pr, reviews))
}

/// One pass over the open approvals that name a PR. Returns how many it
/// resolved.
pub(crate) async fn poll_once(pool: &PgPool, client: &reqwest::Client) -> crate::Result<usize> {
    let open: Vec<(Uuid, Value)> =
        sqlx::query_as("SELECT id, spec FROM waitpoints WHERE kind = 'approval' AND resolved_at IS NULL AND spec ? 'forge' ORDER BY created_at")
            .fetch_all(pool)
            .await?;
    let mut n = 0;
    for (id, spec) in open {
        let (pr, reviews) = match fetch(client, &spec["forge"]).await {
            Ok(x) => x,
            Err(e) => {
                tracing::warn!(approval = %id, error = %e, "reading the approval's PR failed");
                continue;
            }
        };
        let Some(d) = decide(&spec, &pr, &reviews) else { continue };
        let form = json!({ "action": d.action, "note": d.note, "source": "forge", "review_url": d.review_url });
        match resolve_approval(pool, id, form, &d.by).await {
            Ok(_) => {
                tracing::info!(approval = %id, action = %d.action, by = %d.by, "approval answered on the forge");
                n += 1;
            }
            Err(ResolveError::AlreadyResolved | ResolveError::NotFound) => {}
            Err(e) => tracing::warn!(approval = %id, error = %e, "resolving approval from forge review failed"),
        }
    }
    Ok(n)
}

/// Poll every `every` until shutdown. Runs beside the engine loop so a slow
/// forge never delays a tick.
pub(crate) async fn run(pool: PgPool, every: Duration, mut shutdown: tokio::sync::watch::Receiver<bool>) {
    let client = reqwest::Client::builder().timeout(Duration::from_secs(20)).build().unwrap_or_default();
    loop {
        if let Err(e) = poll_once(&pool, &client).await {
            tracing::warn!(error = %e, "forge review poll failed");
        }
        tokio::select! {
            _ = shutdown.changed() => break,
            () = tokio::time::sleep(every) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec() -> Value {
        json!({
            "form": {"action": ["merge", "revise", "close"]},
            "forge": {"url": "https://forge.test", "repo": "o/r", "pr": "7", "approvers": ["boss"]}
        })
    }

    fn pr(sha: &str) -> Value {
        json!({"state": "open", "merged": false, "head": {"sha": sha}})
    }

    fn review(user: &str, state: &str, sha: &str, body: &str) -> Value {
        json!({"user": {"login": user}, "state": state, "commit_id": sha, "body": body, "html_url": "https://forge.test/r"})
    }

    #[test]
    fn approval_on_head_merges() {
        let d = decide(&spec(), &pr("abc"), &[review("boss", "APPROVED", "abc", "lgtm")]).unwrap();
        assert_eq!((d.action.as_str(), d.by.as_str()), ("merge", "forge:boss"));
    }

    #[test]
    fn ignores_strangers_stale_and_dismissed_reviews() {
        let mut dismissed = review("boss", "APPROVED", "abc", "");
        dismissed["dismissed"] = json!(true);
        let reviews = [review("rando", "APPROVED", "abc", ""), review("boss", "APPROVED", "old", ""), review("boss", "COMMENT", "abc", "hm"), dismissed];
        assert_eq!(decide(&spec(), &pr("abc"), &reviews), None);
    }

    #[test]
    fn newest_deciding_review_wins_and_carries_its_note() {
        let reviews = [review("boss", "APPROVED", "abc", ""), review("boss", "REQUEST_CHANGES", "abc", "pin it instead")];
        let d = decide(&spec(), &pr("abc"), &reviews).unwrap();
        assert_eq!((d.action.as_str(), d.note.as_str()), ("revise", "pin it instead"));
    }

    #[test]
    fn closed_closes_but_merged_is_left_alone() {
        let closed = json!({"state": "closed", "merged": false, "head": {"sha": "abc"}});
        assert_eq!(decide(&spec(), &closed, &[]).unwrap().action, "close");
        let merged = json!({"state": "closed", "merged": true, "head": {"sha": "abc"}});
        assert_eq!(decide(&spec(), &merged, &[review("boss", "APPROVED", "abc", "")]), None);
    }

    #[test]
    fn maps_onto_default_actions_and_needs_approvers() {
        let mut s = spec();
        s.as_object_mut().unwrap().remove("form");
        assert_eq!(decide(&s, &pr("abc"), &[review("boss", "APPROVED", "abc", "")]).unwrap().action, "approve");
        assert_eq!(decide(&s, &pr("abc"), &[review("boss", "REQUEST_CHANGES", "abc", "")]).unwrap().action, "reject");
        s["forge"]["approvers"] = json!([]);
        assert_eq!(decide(&s, &pr("abc"), &[review("boss", "APPROVED", "abc", "")]), None);
    }

    #[test]
    fn pr_number_accepts_rendered_strings() {
        assert_eq!(pr_number(&json!({"pr": "36"})), Some(36));
        assert_eq!(pr_number(&json!({"pr": 36})), Some(36));
        assert_eq!(pr_number(&json!({"pr": "x"})), None);
    }
}
