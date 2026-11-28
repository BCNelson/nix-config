//! Best-effort notifications from the engine itself (approvals waiting,
//! runs failing). Steps that notify go through workers (`notify.ntfy`).

use serde_json::json;

#[derive(Debug, Clone, Default)]
pub struct Notifier {
    /// Full ntfy topic URL, e.g. `https://ntfy.sh/<topic>`.
    pub ntfy_url: Option<String>,
    pub ntfy_token: Option<String>,
}

impl Notifier {
    /// Send a notification with an optional click URL and action buttons
    /// (`(label, url)`, opened in the browser). Failures are logged, never
    /// propagated: a dead ntfy must not wedge a run.
    pub async fn send(&self, title: &str, message: &str, click: Option<&str>, actions: &[(&str, &str)]) {
        let Some(url) = &self.ntfy_url else { return };
        let (base, topic) = match url.rsplit_once('/') {
            Some(x) => x,
            None => return,
        };
        let body = json!({
            "topic": topic,
            "title": title,
            "message": message,
            "click": click,
            "actions": actions.iter().map(|(label, u)| json!({"action": "view", "label": label, "url": u})).collect::<Vec<_>>(),
        });
        let mut req = reqwest::Client::new().post(base).json(&body).timeout(std::time::Duration::from_secs(10));
        if let Some(t) = &self.ntfy_token {
            req = req.bearer_auth(t);
        }
        match req.send().await.and_then(|r| r.error_for_status()) {
            Ok(_) => tracing::debug!(title, "sent notification"),
            Err(e) => tracing::warn!(error = %e, title, "notification failed"),
        }
    }
}
