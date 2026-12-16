//! Server-rendered web UI: runs (live log over SSE), workflows (trigger),
//! approvals (the human-only decision page) and API tokens.
//! Plain HTML forms with a per-session CSRF token; one small inline script
//! for the live log.

use std::fmt::Write as _;

use axum::extract::{Form, Path, State};
use axum::http::StatusCode;
use axum::http::Uri;
use axum::response::{Html, IntoResponse, Redirect, Response};
use axum::routing::{get, post};
use axum::Router;
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::api::{create_token_as, resolve_approval_as, run_with_steps, NewToken};
use crate::app::App;
use crate::auth::Principal;

pub fn router() -> Router<App> {
    Router::new()
        .route("/", get(home))
        .route("/runs/{id}", get(run_page))
        .route("/ui/runs/{id}/cancel", post(cancel_run))
        .route("/workflows/{name}", get(workflow_page))
        .route("/ui/workflows/{name}/trigger", post(trigger_form))
        .route("/approvals", get(approvals_page))
        .route("/approvals/{id}", get(approval_page))
        .route("/ui/approvals/{id}", post(approval_form))
        .route("/tokens", get(tokens_page))
        .route("/ui/tokens", post(token_form))
        .route("/ui/tokens/{id}/revoke", post(revoke_form))
}

pub fn esc(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;").replace('\'', "&#39;")
}

const STYLE: &str = r#"
:root{--bg:#f7f7f5;--fg:#1d1d1b;--muted:#6b6b66;--card:#fff;--line:#e3e3de;--accent:#3b5bdb;--ok:#2b8a3e;--bad:#c92a2a;--warn:#e67700}
@media (prefers-color-scheme: dark){:root{--bg:#141413;--fg:#ecebe6;--muted:#9b9a94;--card:#1e1e1c;--line:#33332f;--accent:#748ffc;--ok:#69db7c;--bad:#ff8787;--warn:#ffc078}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.45 system-ui,sans-serif}
header{display:flex;gap:1.2rem;align-items:center;padding:.8rem 1rem;border-bottom:1px solid var(--line);background:var(--card);flex-wrap:wrap}
header b{font-size:1.05rem}header a{color:var(--fg);text-decoration:none}header .who{margin-left:auto;color:var(--muted)}
main{max-width:1100px;margin:0 auto;padding:1rem}h1{font-size:1.3rem}h2{font-size:1.05rem;margin-top:1.6rem}
table{width:100%;border-collapse:collapse;background:var(--card);border:1px solid var(--line)}td,th{padding:.45rem .6rem;border-bottom:1px solid var(--line);text-align:left;vertical-align:top}
th{font-weight:600;color:var(--muted);font-size:.85rem}a{color:var(--accent)}
.s{font-weight:600}.s-succeeded,.s-completed{color:var(--ok)}.s-failed,.s-cancelled{color:var(--bad)}.s-running,.s-waiting,.s-ready{color:var(--warn)}.s-skipped,.s-pending,.s-queued{color:var(--muted)}
pre{background:var(--card);border:1px solid var(--line);padding:.6rem;overflow:auto;max-height:28rem;font-size:.82rem;white-space:pre-wrap;word-break:break-word}
#log{max-height:40rem}.l-stderr{color:var(--bad)}.l-system{color:var(--muted)}.l-agent{color:var(--accent)}.l-tool{color:var(--warn)}
button,input,textarea,select{font:inherit}button{background:var(--accent);color:#fff;border:0;padding:.4rem .9rem;border-radius:4px;cursor:pointer}
button.secondary{background:transparent;color:var(--fg);border:1px solid var(--line)}textarea,input[type=text]{width:100%;background:var(--card);color:var(--fg);border:1px solid var(--line);padding:.4rem}
.card{background:var(--card);border:1px solid var(--line);padding:1rem;margin:1rem 0}.muted{color:var(--muted)}.row{display:flex;gap:.5rem;flex-wrap:wrap}
code{font-size:.88em}
"#;

fn page(p: Option<&Principal>, title: &str, body: &str) -> Html<String> {
    let who = p.map_or_else(|| r#"<a href="/auth/login">log in</a>"#.to_owned(), |p| format!("{} · <a href=\"/auth/logout\">log out</a>", esc(&p.label())));
    let admin = if p.is_some_and(Principal::is_admin) { r#"<a href="/tokens">Tokens</a>"# } else { "" };
    Html(format!(
        r#"<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{t} · foreman</title><style>{STYLE}</style></head><body>
<header><b><a href="/">foreman</a></b><a href="/">Runs</a><a href="/approvals">Approvals</a>{admin}<span class="who">{who}</span></header>
<main>{body}</main></body></html>"#,
        t = esc(title)
    ))
}

fn status(s: &str) -> String {
    format!(r#"<span class="s s-{s}">{s}</span>"#, s = esc(s))
}

fn csrf_field(p: &Principal) -> String {
    format!(r#"<input type="hidden" name="csrf" value="{}">"#, esc(p.csrf().unwrap_or_default()))
}

fn csrf_ok(p: &Principal, given: &str) -> bool {
    matches!(p.csrf(), Some(c) if c == given)
}

/// Not logged in: go log in (and come back), or explain.
fn login_needed(app: &App, uri: &Uri) -> Response {
    if app.config.oidc.is_some() {
        let back = uri.path_and_query().map_or("/", |p| p.as_str());
        return Redirect::to(&format!("/auth/login?return_to={}", urlencode(back))).into_response();
    }
    (StatusCode::UNAUTHORIZED, page(None, "Log in", "<p>OIDC is not configured; use an API token with the JSON API.</p>")).into_response()
}

fn urlencode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

fn error_page(p: &Principal, code: StatusCode, msg: &str) -> Response {
    (code, page(Some(p), "Error", &format!("<h1>{code}</h1><p>{}</p>", esc(msg)))).into_response()
}


async fn home(State(app): State<App>, uri: Uri, p: Option<Principal>) -> Response {
    let Some(p) = p else { return login_needed(&app, &uri) };
    let runs = foreman_store::list_runs(&app.pool, None, None, 60).await.unwrap_or_default();
    let wfs = foreman_store::latest_workflows(&app.pool).await.unwrap_or_default();
    let approvals = if p.is_human() { foreman_engine::open_approvals(&app.pool, None).await.unwrap_or_default() } else { vec![] };
    let mut b = String::new();
    if !approvals.is_empty() {
        let _ = write!(b, r#"<div class="card"><b>{} approval(s) waiting.</b> <a href="/approvals">Review</a></div>"#, approvals.len());
    }
    b.push_str("<h1>Runs</h1><table><tr><th>Workflow</th><th>Status</th><th>Started by</th><th>Created</th></tr>");
    for r in runs.iter().filter(|r| p.allows(&format!("run:{}:read", r.workflow))) {
        let _ = write!(
            b,
            r#"<tr><td><a href="/runs/{id}">{w}</a> <span class="muted">v{v}</span></td><td>{s}</td><td class="muted">{by}</td><td class="muted">{c}</td></tr>"#,
            id = r.id,
            w = esc(&r.workflow),
            v = r.version,
            s = status(&r.status),
            by = esc(&r.triggered_by),
            c = r.created_at.format("%Y-%m-%d %H:%M:%S")
        );
    }
    if runs.is_empty() {
        b.push_str(r#"<tr><td colspan="4" class="muted">No runs yet.</td></tr>"#);
    }
    b.push_str("</table><h2>Workflows</h2><table><tr><th>Name</th><th>Version</th><th>Description</th></tr>");
    for w in wfs.iter().filter(|w| p.allows(&format!("workflow:{}:read", w.name))) {
        let _ = write!(
            b,
            r#"<tr><td><a href="/workflows/{n}">{n}</a></td><td>v{v}</td><td class="muted">{d}</td></tr>"#,
            n = esc(&w.name),
            v = w.version,
            d = esc(w.spec.get("description").and_then(Value::as_str).unwrap_or(""))
        );
    }
    b.push_str("</table>");
    page(Some(&p), "Runs", &b).into_response()
}

const LIVE_LOG: &str = r#"<script>
(() => {
  const log = document.getElementById('log'), st = document.getElementById('status');
  const es = new EventSource(log.dataset.src);
  es.addEventListener('log', e => {
    const l = JSON.parse(e.data), div = document.createElement('div');
    div.className = 'l-' + l.stream;
    div.textContent = (l.step_id ? '[' + l.step_id + '] ' : '') + l.line;
    const stick = log.scrollTop + log.clientHeight >= log.scrollHeight - 8;
    log.appendChild(div);
    if (stick) log.scrollTop = log.scrollHeight;
  });
  let first = true;
  es.addEventListener('status', e => { if (!first && st.textContent !== e.data) location.reload(); first = false; st.textContent = e.data; });
  es.addEventListener('end', () => es.close());
})();
</script>"#;

async fn run_page(State(app): State<App>, uri: Uri, p: Option<Principal>, Path(id): Path<Uuid>) -> Response {
    let Some(p) = p else { return login_needed(&app, &uri) };
    let run = match run_with_steps(&app, &p, id).await {
        Ok(r) => r,
        Err(_) => return error_page(&p, StatusCode::NOT_FOUND, "no such run (or no access)"),
    };
    let wf = run["workflow"].as_str().unwrap_or_default();
    let st = run["status"].as_str().unwrap_or_default();
    let mut b = format!(
        r#"<h1><a href="/workflows/{w}">{w}</a> run</h1><p>Status: <span id="status" class="s s-{st}">{st}</span> · started by {by} · <code>{id}</code></p>"#,
        w = esc(wf),
        st = esc(st),
        by = esc(run["triggered_by"].as_str().unwrap_or_default())
    );
    if matches!(st, "queued" | "running" | "waiting") && p.allows(&format!("run:{wf}:cancel")) && p.is_human() {
        let _ = write!(b, r#"<form method="post" action="/ui/runs/{id}/cancel">{}<button class="secondary">Cancel run</button></form>"#, csrf_field(&p));
    }
    if let Some(e) = run.get("error").filter(|e| !e.is_null()) {
        let _ = write!(b, "<div class=\"card\"><b>Error</b><pre>{}</pre></div>", esc(&serde_json::to_string_pretty(e).unwrap_or_default()));
    }
    b.push_str("<h2>Steps</h2><table><tr><th>Step</th><th>Status</th><th>Attempt</th><th>Output / error</th></tr>");
    let mut steps: Vec<&Value> = run["steps"].as_array().map(|a| a.iter().collect()).unwrap_or_default();
    steps.sort_by_key(|s| (s["section"] != "main", s["started_at"].as_str().map(str::to_owned).unwrap_or_else(|| "~".into())));
    for s in steps {
        let detail = [("output", &s["output"]), ("error", &s["error"])]
            .iter()
            .filter(|(_, v)| !v.is_null())
            .map(|(k, v)| format!("<details><summary>{k}</summary><pre>{}</pre></details>", esc(&serde_json::to_string_pretty(v).unwrap_or_default())))
            .collect::<String>();
        let _ = write!(
            b,
            r#"<tr><td>{id}{sec}</td><td>{s}</td><td>{a}{it}</td><td>{detail}</td></tr>"#,
            id = esc(s["step_id"].as_str().unwrap_or_default()),
            sec = if s["section"] == "on_failure" { r#" <span class="muted">(on_failure)</span>"# } else { "" },
            s = status(s["status"].as_str().unwrap_or_default()),
            a = s["attempt"],
            it = if s["iteration"].as_i64().unwrap_or(0) > 0 { format!(" · loop {}", s["iteration"]) } else { String::new() },
        );
    }
    let _ = write!(
        b,
        r#"</table><h2>Log</h2><pre id="log" data-src="/api/v1/runs/{id}/stream"></pre>{LIVE_LOG}<h2>Input</h2><pre>{}</pre>"#,
        esc(&serde_json::to_string_pretty(&run["input"]).unwrap_or_default())
    );
    page(Some(&p), wf, &b).into_response()
}

#[derive(Deserialize)]
struct CsrfForm {
    csrf: String,
}

async fn cancel_run(State(app): State<App>, p: Principal, Path(id): Path<Uuid>, Form(f): Form<CsrfForm>) -> Response {
    if !csrf_ok(&p, &f.csrf) {
        return error_page(&p, StatusCode::FORBIDDEN, "bad CSRF token");
    }
    let Ok(Some(run)) = foreman_store::get_run(&app.pool, id).await else { return error_page(&p, StatusCode::NOT_FOUND, "no such run") };
    if !p.allows(&format!("run:{}:cancel", run.workflow)) {
        return error_page(&p, StatusCode::FORBIDDEN, "you may not cancel this run");
    }
    let _ = foreman_engine::cancel_run(&app.pool, id, &p.label()).await;
    Redirect::to(&format!("/runs/{id}")).into_response()
}

async fn workflow_page(State(app): State<App>, uri: Uri, p: Option<Principal>, Path(name): Path<String>) -> Response {
    let Some(p) = p else { return login_needed(&app, &uri) };
    if !p.allows(&format!("workflow:{name}:read")) {
        return error_page(&p, StatusCode::FORBIDDEN, "no access");
    }
    let Ok(Some(w)) = foreman_store::latest_workflow(&app.pool, &name).await else { return error_page(&p, StatusCode::NOT_FOUND, "no such workflow") };
    let mut b = format!(
        "<h1>{n}</h1><p class=\"muted\">v{v} · {src}</p>",
        n = esc(&name),
        v = w.version,
        src = esc(&w.source)
    );
    if p.allows(&format!("workflow:{name}:trigger")) && p.is_human() {
        let _ = write!(
            b,
            r#"<div class="card"><form method="post" action="/ui/workflows/{n}/trigger">{csrf}<label>Input (JSON)<textarea name="input" rows="4">{{}}</textarea></label><p><button>Run now</button></p></form></div>"#,
            n = esc(&name),
            csrf = csrf_field(&p)
        );
    }
    let runs = foreman_store::list_runs(&app.pool, Some(&name), None, 20).await.unwrap_or_default();
    b.push_str("<h2>Recent runs</h2><table><tr><th>Run</th><th>Status</th><th>Created</th></tr>");
    for r in runs {
        let _ = write!(b, r#"<tr><td><a href="/runs/{id}">{id}</a></td><td>{s}</td><td class="muted">{c}</td></tr>"#, id = r.id, s = status(&r.status), c = r.created_at.format("%Y-%m-%d %H:%M:%S"));
    }
    let _ = write!(b, "</table><h2>Definition</h2><pre>{}</pre>", esc(&serde_json::to_string_pretty(&w.spec).unwrap_or_default()));
    page(Some(&p), &name, &b).into_response()
}

#[derive(Deserialize)]
struct TriggerForm {
    csrf: String,
    input: String,
}

async fn trigger_form(State(app): State<App>, p: Principal, Path(name): Path<String>, Form(f): Form<TriggerForm>) -> Response {
    if !csrf_ok(&p, &f.csrf) {
        return error_page(&p, StatusCode::FORBIDDEN, "bad CSRF token");
    }
    if !p.allows(&format!("workflow:{name}:trigger")) {
        return error_page(&p, StatusCode::FORBIDDEN, "you may not trigger this workflow");
    }
    let input: Value = match serde_json::from_str(if f.input.trim().is_empty() { "{}" } else { &f.input }) {
        Ok(v) => v,
        Err(e) => return error_page(&p, StatusCode::UNPROCESSABLE_ENTITY, &format!("input is not JSON: {e}")),
    };
    match foreman_engine::trigger(&app.pool, &name, input, foreman_engine::TriggerOpts { by: p.label(), ..Default::default() }).await {
        Ok(o) => match o.run_id() {
            Some(id) => Redirect::to(&format!("/runs/{id}")).into_response(),
            None => error_page(&p, StatusCode::OK, &format!("not started: {}", serde_json::to_string(&o).unwrap_or_default())),
        },
        Err(e) => error_page(&p, StatusCode::UNPROCESSABLE_ENTITY, &e.to_string()),
    }
}

async fn approvals_page(State(app): State<App>, uri: Uri, p: Option<Principal>) -> Response {
    let Some(p) = p else { return login_needed(&app, &uri) };
    if !p.is_human() {
        return error_page(&p, StatusCode::FORBIDDEN, "approvals are for humans");
    }
    let rows = foreman_engine::open_approvals(&app.pool, None).await.unwrap_or_default();
    let mut b = String::from("<h1>Waiting for approval</h1><table><tr><th>Workflow</th><th>Step</th><th>Waiting since</th><th>Deadline</th></tr>");
    for a in &rows {
        let _ = write!(
            b,
            r#"<tr><td><a href="/approvals/{id}">{w}</a></td><td>{s}</td><td class="muted">{c}</td><td class="muted">{d}</td></tr>"#,
            id = a.id,
            w = esc(&a.workflow),
            s = esc(&a.step_id),
            c = a.created_at.format("%Y-%m-%d %H:%M"),
            d = a.timeout_at.map(|t| t.format("%Y-%m-%d %H:%M").to_string()).unwrap_or_default()
        );
    }
    if rows.is_empty() {
        b.push_str(r#"<tr><td colspan="4" class="muted">Nothing waiting.</td></tr>"#);
    }
    b.push_str("</table>");
    page(Some(&p), "Approvals", &b).into_response()
}

async fn approval_page(State(app): State<App>, uri: Uri, p: Option<Principal>, Path(id): Path<Uuid>) -> Response {
    let Some(p) = p else { return login_needed(&app, &uri) };
    if !p.is_human() {
        return error_page(&p, StatusCode::FORBIDDEN, "approvals are for humans");
    }
    let Ok(rows) = foreman_engine::open_approvals(&app.pool, Some(id)).await else { return error_page(&p, StatusCode::INTERNAL_SERVER_ERROR, "db error") };
    let Some(a) = rows.first() else { return error_page(&p, StatusCode::NOT_FOUND, "no such approval") };
    let title = a.spec.get("title").and_then(Value::as_str).unwrap_or("Approval needed");
    let mut b = format!(
        r#"<h1>{t}</h1><p><a href="/runs/{run}">{w}</a> · step <code>{s}</code></p>"#,
        t = esc(title),
        run = a.run_id,
        w = esc(&a.workflow),
        s = esc(&a.step_id)
    );
    if let Some(m) = a.spec.get("message").and_then(Value::as_str) {
        let _ = write!(b, "<div class=\"card\"><pre>{}</pre></div>", esc(m));
    }
    if let Some(f) = a.spec.get("forge") {
        let s = |k: &str| f.get(k).map(|v| v.as_str().map_or_else(|| v.to_string(), str::to_owned)).unwrap_or_default();
        let url = format!("{}/{}/pulls/{}", s("url").trim_end_matches('/'), s("repo"), s("pr"));
        let _ = write!(b, r#"<p>Or review <a href="{u}">the PR</a> on the forge: approve or request changes there.</p>"#, u = esc(&url));
    }
    if let Some(ctx) = a.spec.get("context").filter(|c| !c.is_null()) {
        let _ = write!(b, "<details open><summary>Context</summary><pre>{}</pre></details>", esc(&serde_json::to_string_pretty(ctx).unwrap_or_default()));
    }
    if let Some(at) = a.resolved_at {
        let _ = write!(
            b,
            "<p>Resolved {} by {}: <pre>{}</pre></p>",
            at.format("%Y-%m-%d %H:%M"),
            esc(a.resolved_by.as_deref().unwrap_or("?")),
            esc(&serde_json::to_string_pretty(&a.resolution).unwrap_or_default())
        );
        return page(Some(&p), title, &b).into_response();
    }
    let stale = matches!(&p, Principal::User { auth_time, .. } if chrono::Utc::now() - *auth_time > chrono::Duration::minutes(10));
    if a.spec.get("step_up").and_then(Value::as_bool) == Some(true) && stale && !app.dev_login {
        let _ = write!(
            b,
            r#"<div class="card">This decision needs a fresh login. <a href="/auth/login?fresh=1&return_to={}">Re-authenticate</a></div>"#,
            urlencode(&format!("/approvals/{id}"))
        );
        return page(Some(&p), title, &b).into_response();
    }
    let actions: Vec<String> = a
        .spec
        .pointer("/form/action")
        .and_then(Value::as_array)
        .map(|x| x.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
        .unwrap_or_else(|| vec!["approve".into(), "reject".into()]);
    let _ = write!(b, r#"<form method="post" action="/ui/approvals/{id}" class="card">{}<label>Note<textarea name="note" rows="3"></textarea></label><p class="row">"#, csrf_field(&p));
    for (i, act) in actions.iter().enumerate() {
        let class = if i == 0 { "" } else { " class=\"secondary\"" };
        let _ = write!(b, r#"<button name="action" value="{a}"{class}>{a}</button>"#, a = esc(act));
    }
    b.push_str("</p></form>");
    page(Some(&p), title, &b).into_response()
}

#[derive(Deserialize)]
struct ApprovalForm {
    csrf: String,
    action: String,
    #[serde(default)]
    note: String,
}

async fn approval_form(State(app): State<App>, p: Principal, Path(id): Path<Uuid>, Form(f): Form<ApprovalForm>) -> Response {
    if !csrf_ok(&p, &f.csrf) {
        return error_page(&p, StatusCode::FORBIDDEN, "bad CSRF token");
    }
    match resolve_approval_as(&app, &p, id, json!({ "action": f.action, "note": f.note })).await {
        Ok(_) => Redirect::to(&format!("/approvals/{id}")).into_response(),
        Err(e) => {
            let r = e.into_response();
            let code = r.status();
            error_page(&p, code, "could not resolve the approval (already decided, a wrong action, or a fresh login is needed)")
        }
    }
}

async fn tokens_page(State(app): State<App>, uri: Uri, p: Option<Principal>) -> Response {
    let Some(p) = p else { return login_needed(&app, &uri) };
    if !p.is_admin() {
        return error_page(&p, StatusCode::FORBIDDEN, "admins only");
    }
    render_tokens(&app, &p, None).await
}

async fn render_tokens(app: &App, p: &Principal, fresh: Option<&str>) -> Response {
    let tokens = foreman_store::list_tokens(&app.pool).await.unwrap_or_default();
    let mut b = String::from("<h1>API tokens</h1>");
    if let Some(secret) = fresh {
        let _ = write!(b, r#"<div class="card"><b>New token (shown once):</b><pre>{}</pre></div>"#, esc(secret));
    }
    let _ = write!(
        b,
        r#"<form method="post" action="/ui/tokens" class="card">{csrf}<label>Name<input type="text" name="name" required></label>
<label>Scopes (comma or space separated, e.g. <code>workflow:flake-bump-fix:trigger</code>)<input type="text" name="scopes" required></label>
<label>Expires in (e.g. 90d; empty = never)<input type="text" name="expires_in"></label><p><button>Create token</button></p></form>
<table><tr><th>Name</th><th>Scopes</th><th>Created</th><th>Last used</th><th></th></tr>"#,
        csrf = csrf_field(p)
    );
    for t in tokens.iter().filter(|t| !t.created_by.eq("worker")) {
        let revoke = if t.revoked_at.is_some() {
            "<span class=\"muted\">revoked</span>".to_owned()
        } else {
            format!(r#"<form method="post" action="/ui/tokens/{}/revoke">{}<button class="secondary">Revoke</button></form>"#, t.id, csrf_field(p))
        };
        let _ = write!(
            b,
            "<tr><td>{n}</td><td><code>{s}</code></td><td class=\"muted\">{c} by {by}</td><td class=\"muted\">{u}</td><td>{revoke}</td></tr>",
            n = esc(&t.name),
            s = esc(&t.scopes.join(" ")),
            c = t.created_at.format("%Y-%m-%d"),
            by = esc(&t.created_by),
            u = t.last_used_at.map(|d| d.format("%Y-%m-%d %H:%M").to_string()).unwrap_or_else(|| "never".into())
        );
    }
    b.push_str("</table>");
    page(Some(p), "Tokens", &b).into_response()
}

#[derive(Deserialize)]
struct TokenForm {
    csrf: String,
    name: String,
    scopes: String,
    #[serde(default)]
    expires_in: String,
}

async fn token_form(State(app): State<App>, p: Principal, Form(f): Form<TokenForm>) -> Response {
    if !csrf_ok(&p, &f.csrf) {
        return error_page(&p, StatusCode::FORBIDDEN, "bad CSRF token");
    }
    let scopes = f.scopes.split([',', ' ']).filter(|s| !s.is_empty()).map(str::to_owned).collect();
    match create_token_as(&app, &p, NewToken { name: f.name, scopes, expires_in: Some(f.expires_in) }).await {
        Ok(v) => render_tokens(&app, &p, v["token"].as_str()).await,
        Err(e) => {
            let code = e.into_response().status();
            error_page(&p, code, "could not create the token")
        }
    }
}

async fn revoke_form(State(app): State<App>, p: Principal, Path(id): Path<Uuid>, Form(f): Form<CsrfForm>) -> Response {
    if !csrf_ok(&p, &f.csrf) || !p.is_admin() {
        return error_page(&p, StatusCode::FORBIDDEN, "forbidden");
    }
    let _ = foreman_store::revoke_token(&app.pool, id).await;
    let _ = foreman_store::audit(&app.pool, &p.label(), "token.revoke", Some(&id.to_string()), json!({})).await;
    Redirect::to("/tokens").into_response()
}
