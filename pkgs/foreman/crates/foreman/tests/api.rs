//! The HTTP surface end to end: tokens and scopes, webhooks, SSE, human-only
//! approvals, the OIDC login flow against a mock identity provider, the web
//! UI, and both MCP endpoints. Needs FOREMAN_TEST_DATABASE_URL.

use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::Json;
use axum::extract::State;
use axum::routing::{get, post};
use base64::Engine;
use foreman::app::App;
use foreman_engine::EngineConfig;
use foreman_store::sqlx::{self, PgPool};
use foreman_worker::{Config, Worker};
use hmac::{KeyInit, Mac};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

struct Server {
    pool: PgPool,
    url: String,
    _dir: tempfile::TempDir,
    stop: CancellationToken,
    engine_stop: tokio::sync::watch::Sender<bool>,
}

fn with_db(url: &str, db: &str) -> String {
    let (head, query) = url.split_once('?').map_or((url, None), |(h, q)| (h, Some(q)));
    let base = head.rsplit_once('/').map_or(head, |(b, _)| b);
    query.map_or_else(|| format!("{base}/{db}"), |q| format!("{base}/{db}?{q}"))
}

async fn fresh_db() -> Option<PgPool> {
    let admin_url = std::env::var("FOREMAN_TEST_DATABASE_URL").ok()?;
    let admin = foreman_store::connect(&admin_url, 1).await.unwrap();
    let db = format!("t_{}", Uuid::new_v4().simple());
    sqlx::query(sqlx::AssertSqlSafe(format!("CREATE DATABASE {db}"))).execute(&admin).await.unwrap();
    let pool = foreman_store::connect(&with_db(&admin_url, &db), 20).await.unwrap();
    foreman_store::migrate(&pool).await.unwrap();
    Some(pool)
}

impl Server {
    async fn start(dev_login: bool, config: impl FnOnce(&std::path::Path, &mut Config)) -> Option<Self> {
        let pool = fresh_db().await?;
        Some(Self::start_on(pool, dev_login, config).await)
    }

    async fn start_on(pool: PgPool, dev_login: bool, config: impl FnOnce(&std::path::Path, &mut Config)) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let url = format!("http://{addr}");
        let mut cfg = Config { base_url: Some(url.clone()), ..Default::default() };
        cfg.worker.workspaces_dir = dir.path().join("ws");
        config(dir.path(), &mut cfg);
        let ecfg = EngineConfig { base_url: url.clone(), ..Default::default() };
        let app = App::new(pool.clone(), cfg.clone(), ecfg.clone(), dev_login);
        let stop = CancellationToken::new();
        let (engine_stop, rx) = tokio::sync::watch::channel(false);
        tokio::spawn(foreman_engine::run_engine(pool.clone(), ecfg, rx));
        tokio::spawn(Worker::new(pool.clone(), cfg, "api-test".into()).run(stop.clone()));
        let router = foreman::router(&app);
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        Self { pool, url, _dir: dir, stop, engine_stop }
    }

    async fn register(&self, yaml: &str) {
        let wf = foreman_core::Workflow::from_yaml(yaml).unwrap();
        foreman_store::register_workflow(&self.pool, &wf, "test").await.unwrap();
    }

    async fn token(&self, scopes: &[&str]) -> String {
        let scopes: Vec<String> = scopes.iter().map(|s| (*s).to_owned()).collect();
        foreman_store::create_token(&self.pool, "test", &scopes, "test", None).await.unwrap().1
    }

    async fn wait(&self, run: &str) -> String {
        for _ in 0..300 {
            let s: String = sqlx::query_scalar("SELECT status::text FROM runs WHERE id = $1::uuid").bind(run).fetch_one(&self.pool).await.unwrap();
            if matches!(s.as_str(), "succeeded" | "failed" | "cancelled") {
                return s;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("run {run} did not finish");
    }

    fn stop(self) {
        self.stop.cancel();
        let _ = self.engine_stop.send(true);
    }
}

macro_rules! server {
    ($dev:expr) => {
        server!($dev, |_, _| {})
    };
    ($dev:expr, $cfg:expr) => {
        match Server::start($dev, $cfg).await {
            Some(s) => s,
            None => {
                eprintln!("FOREMAN_TEST_DATABASE_URL not set; skipping");
                return;
            }
        }
    };
}

fn client() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap()
}

const HELLO: &str = "name: hello\nsteps:\n  - {id: s, kind: shell.run, with: {cmd: \"for i in 1 2 3; do echo line $i; done; echo {{ input.who }}\"}}\n";

#[tokio::test(flavor = "multi_thread")]
async fn tokens_scope_every_route() {
    let s = server!(false);
    s.register(HELLO).await;
    s.register("name: other\nsteps:\n  - {id: a, kind: noop}\n").await;
    let c = client();
    let tok = s.token(&["workflow:hello:trigger", "run:hello:read"]).await;

    let r = c.post(format!("{}/api/v1/workflows/hello/trigger", s.url)).json(&json!({"input": {"who": "api"}})).send().await.unwrap();
    assert_eq!(r.status(), 401, "no credentials");

    let r = c.post(format!("{}/api/v1/workflows/hello/trigger", s.url)).bearer_auth(&tok).json(&json!({"input": {"who": "api"}})).send().await.unwrap();
    assert_eq!(r.status(), 200);
    let out: Value = r.json().await.unwrap();
    assert_eq!(out["outcome"], "started");
    let run = out["run_id"].as_str().unwrap().to_owned();
    assert!(out["url"].as_str().unwrap().ends_with(&run));
    assert_eq!(s.wait(&run).await, "succeeded");

    let r = c.get(format!("{}/api/v1/runs/{run}", s.url)).bearer_auth(&tok).send().await.unwrap();
    let body: Value = r.json().await.unwrap();
    assert_eq!(body["steps"][0]["output"]["stdout"], "line 1\nline 2\nline 3\napi");

    let r = c.post(format!("{}/api/v1/workflows/other/trigger", s.url)).bearer_auth(&tok).send().await.unwrap();
    assert_eq!(r.status(), 403, "scope is per workflow");
    let r = c.get(format!("{}/api/v1/tokens", s.url)).bearer_auth(&tok).send().await.unwrap();
    assert_eq!(r.status(), 403, "token management is human-only");
    let r = c.get(format!("{}/api/v1/approvals", s.url)).bearer_auth(&tok).send().await.unwrap();
    assert_eq!(r.status(), 403, "approvals are human-only");

    let r = c.get(format!("{}/api/v1/runs/{run}/log", s.url)).bearer_auth(&tok).send().await.unwrap();
    let log: Value = r.json().await.unwrap();
    assert!(log.as_array().unwrap().iter().any(|l| l["line"] == "line 2"));

    // Even an admin-scoped token cannot do human-only things.
    let admin = s.token(&["admin"]).await;
    let r = c.post(format!("{}/api/v1/tokens", s.url)).bearer_auth(&admin).json(&json!({"name": "x", "scopes": ["admin"]})).send().await.unwrap();
    assert_eq!(r.status(), 403);

    let id: Uuid = sqlx::query_scalar("SELECT id FROM api_tokens WHERE name = 'test' ORDER BY created_at LIMIT 1").fetch_one(&s.pool).await.unwrap();
    foreman_store::revoke_token(&s.pool, id).await.unwrap();
    let r = c.post(format!("{}/api/v1/workflows/hello/trigger", s.url)).bearer_auth(&tok).send().await.unwrap();
    assert_eq!(r.status(), 401, "revoked");

    let audit: i64 = sqlx::query_scalar("SELECT count(*) FROM audit_log WHERE action = 'run.trigger' AND principal = 'token:test'").fetch_one(&s.pool).await.unwrap();
    assert_eq!(audit, 1);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn serves_issuer_discovery_and_jwks() {
    let s = server!(false, |dir, cfg| {
        cfg.issuer = Some(serde_json::from_value(json!({"key_file": dir.join("issuer/key.pem")})).unwrap());
    });
    let c = client();
    let d: Value = c.get(format!("{}/.well-known/openid-configuration", s.url)).send().await.unwrap().json().await.unwrap();
    assert_eq!(d["issuer"], s.url);
    assert_eq!(d["jwks_uri"], format!("{}/.well-known/jwks.json", s.url));
    let jwks: Value = c.get(format!("{}/.well-known/jwks.json", s.url)).send().await.unwrap().json().await.unwrap();
    assert_eq!(jwks["keys"][0]["kty"], "RSA");
    assert_eq!(jwks["keys"][0]["alg"], "RS256");
    s.stop();
    // Without an issuer configured, the endpoints don't exist.
    let s = server!(false);
    let r = client().get(format!("{}/.well-known/jwks.json", s.url)).send().await.unwrap();
    assert_eq!(r.status(), 404);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn sse_streams_log_until_done() {
    let s = server!(false);
    s.register(HELLO).await;
    let tok = s.token(&["workflow:*:trigger", "run:*:read"]).await;
    let c = client();
    let out: Value = c.post(format!("{}/api/v1/workflows/hello/trigger", s.url)).bearer_auth(&tok).json(&json!({"input": {"who": "sse"}})).send().await.unwrap().json().await.unwrap();
    let run = out["run_id"].as_str().unwrap();
    let body = tokio::time::timeout(Duration::from_secs(30), async {
        c.get(format!("{}/api/v1/runs/{run}/stream", s.url)).bearer_auth(&tok).send().await.unwrap().text().await.unwrap()
    })
    .await
    .expect("stream ends when the run is done");
    assert!(body.contains("event: log"), "{body}");
    assert!(body.contains("line 3"), "{body}");
    assert!(body.contains("event: end\ndata: succeeded"), "{body}");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn webhooks_verify_hmac_and_dedupe_deliveries() {
    let s = server!(false, |dir, cfg| {
        std::fs::write(dir.join("hook-secret"), "s3cret").unwrap();
        cfg.webhooks.insert("pr".into(), serde_json::from_value(json!({"kind": "hmac_forgejo", "secret_file": dir.join("hook-secret")})).unwrap());
    });
    s.register(
        "name: pr\ntriggers: [{webhook: {auth: hmac_forgejo, filter: \"input.event == 'pull_request'\"}}]\nsteps:\n  - {id: a, kind: transform, with: {value: \"{{ input.payload.number }}\"}}\n",
    )
    .await;
    let c = client();
    let body = json!({"number": 42}).to_string();
    let sign = |b: &str| {
        let mut m = hmac::Hmac::<sha2::Sha256>::new_from_slice(b"s3cret").unwrap();
        m.update(b.as_bytes());
        hex::encode(m.finalize().into_bytes())
    };
    let post = |sig: String, event: &'static str, delivery: &'static str| {
        c.post(format!("{}/hooks/pr", s.url))
            .header("X-Forgejo-Signature", sig)
            .header("X-Forgejo-Event", event)
            .header("X-Forgejo-Delivery", delivery)
            .body(body.clone())
            .send()
    };
    assert_eq!(post("00".repeat(32), "pull_request", "d1").await.unwrap().status(), 401, "bad signature");
    let r: Value = post(sign(&body), "pull_request", "d1").await.unwrap().json().await.unwrap();
    assert_eq!(r["outcome"], "started", "{r}");
    let r: Value = post(sign(&body), "pull_request", "d1").await.unwrap().json().await.unwrap();
    assert_eq!(r["outcome"], "deduplicated", "redelivery of the same id");
    let r: Value = post(sign(&body), "push", "d2").await.unwrap().json().await.unwrap();
    assert_eq!(r["outcome"], "skipped", "filter rejects other events");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn bearer_webhooks_check_the_shared_secret_and_filter() {
    let s = server!(false, |dir, cfg| {
        std::fs::write(dir.join("am-secret"), "am-s3cret\n").unwrap();
        cfg.webhooks.insert("alerts".into(), serde_json::from_value(json!({"kind": "bearer", "secret_file": dir.join("am-secret")})).unwrap());
    });
    s.register(
        "name: alerts\ntriggers: [{webhook: {auth: bearer, filter: \"input.payload.alerts.size() > 0\"}}]\nsteps:\n  - {id: a, kind: transform, with: {value: \"{{ input.payload.alerts[0].labels.alertname }}\"}}\n",
    )
    .await;
    let c = client();
    // Alertmanager's webhook shape, trimmed.
    let alert = json!({"status": "firing", "alerts": [{"status": "firing", "labels": {"alertname": "HostDown", "host": "vor"}, "fingerprint": "abc"}]});
    let post = |auth: Option<&'static str>, body: Value| {
        let mut r = c.post(format!("{}/hooks/alerts", s.url)).json(&body);
        if let Some(a) = auth {
            r = r.header("Authorization", a);
        }
        r.send()
    };
    assert_eq!(post(None, alert.clone()).await.unwrap().status(), 401, "no token");
    assert_eq!(post(Some("Bearer wrong"), alert.clone()).await.unwrap().status(), 401, "wrong token");
    let r: Value = post(Some("Bearer am-s3cret"), json!({"status": "firing", "alerts": []})).await.unwrap().json().await.unwrap();
    assert_eq!(r["outcome"], "skipped", "filter sees the payload: {r}");
    let r: Value = post(Some("Bearer am-s3cret"), alert).await.unwrap().json().await.unwrap();
    assert_eq!(r["outcome"], "started", "{r}");
    let run = r["run_id"].as_str().unwrap().to_owned();
    assert_eq!(s.wait(&run).await, "succeeded");
    let by: String = sqlx::query_scalar("SELECT triggered_by FROM runs WHERE id = $1::uuid").bind(&run).fetch_one(&s.pool).await.unwrap();
    assert_eq!(by, "webhook:bearer");
    s.stop();
}

/// A mock OIDC provider. `/token` returns an id_token carrying the nonce and
/// groups the test set.
#[derive(Clone, Default)]
struct Idp {
    nonce: Arc<Mutex<String>>,
    groups: Arc<Mutex<Vec<String>>>,
    url: Arc<Mutex<String>>,
}

async fn start_idp() -> (SocketAddr, Idp) {
    let idp = Idp::default();
    let app = axum::Router::new()
        .route(
            "/.well-known/openid-configuration",
            get(|State(i): State<Idp>| async move {
                let u = i.url.lock().unwrap().clone();
                Json(json!({"issuer": u, "authorization_endpoint": format!("{u}/authorize"), "token_endpoint": format!("{u}/token"), "jwks_uri": format!("{u}/jwks")}))
            }),
        )
        .route(
            "/token",
            post(|State(i): State<Idp>, body: String| async move {
                assert!(body.contains("code_verifier="), "PKCE verifier is sent: {body}");
                let claims = json!({
                    "iss": *i.url.lock().unwrap(), "aud": "foreman", "sub": "u1", "preferred_username": "brad",
                    "nonce": *i.nonce.lock().unwrap(), "exp": chrono::Utc::now().timestamp() + 300,
                    "auth_time": chrono::Utc::now().timestamp(), "groups": *i.groups.lock().unwrap(),
                });
                let enc = |v: &Value| base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(v.to_string());
                let jwt = format!("{}.{}.sig", enc(&json!({"alg": "RS256"})), enc(&claims));
                Json(json!({"access_token": "at", "token_type": "Bearer", "id_token": jwt}))
            }),
        )
        .with_state(idp.clone());
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    *idp.url.lock().unwrap() = format!("http://{addr}/application/o/foreman");
    let app = axum::Router::new().nest("/application/o/foreman", app);
    tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
    (addr, idp)
}

fn query_param(url: &str, name: &str) -> String {
    reqwest::Url::parse(url).unwrap().query_pairs().find(|(k, _)| k == name).map(|(_, v)| v.into_owned()).unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn oidc_login_ui_and_human_approval() {
    let (_, idp) = start_idp().await;
    let issuer = idp.url.lock().unwrap().clone();
    let s = server!(false, |dir, cfg| {
        std::fs::write(dir.join("client-secret"), "cs").unwrap();
        cfg.oidc = Some(
            serde_json::from_value(json!({"issuer": issuer, "client_id": "foreman", "client_secret_file": dir.join("client-secret"),
                                          "admin_group": "foreman_admins", "operator_group": "foreman_operators"}))
            .unwrap(),
        );
    });
    s.register(
        "name: gated\nsteps:\n  - {id: ask, kind: wait.approval, with: {title: \"Merge?\", message: \"PR #7\", form: {action: [merge, close]}, timeout: 1h, step_up: true}}\n  - {id: after, kind: noop, needs: [ask], if: \"steps.ask.output.action == 'merge'\"}\n",
    )
    .await;
    let c = client();

    // Not logged in: the UI sends you to log in, keeping where you were going.
    let r = c.get(format!("{}/approvals", s.url)).send().await.unwrap();
    assert_eq!(r.status(), 303);
    assert_eq!(r.headers()["location"], "/auth/login?return_to=/approvals");

    let login = |groups: Vec<&'static str>| {
        let (c, url, idp) = (c.clone(), s.url.clone(), idp.clone());
        async move {
            *idp.groups.lock().unwrap() = groups.into_iter().map(str::to_owned).collect();
            let r = c.get(format!("{url}/auth/login?return_to=/approvals")).send().await.unwrap();
            let loc = r.headers()["location"].to_str().unwrap().to_owned();
            assert!(loc.contains("code_challenge_method=S256"), "{loc}");
            *idp.nonce.lock().unwrap() = query_param(&loc, "nonce");
            let state = query_param(&loc, "state");
            c.get(format!("{url}/auth/callback?code=abc&state={state}")).send().await.unwrap()
        }
    };
    let r = login(vec!["somebody_else"]).await;
    assert_eq!(r.status(), 403, "not in a foreman group");

    let r = login(vec!["foreman_operators"]).await;
    assert_eq!(r.status(), 303);
    assert_eq!(r.headers()["location"], "/approvals");
    let cookie = r.headers()["set-cookie"].to_str().unwrap().split(';').next().unwrap().to_owned();
    assert!(cookie.starts_with("foreman_session="));
    let who: Value = c.get(format!("{}/api/v1/whoami", s.url)).header("cookie", &cookie).send().await.unwrap().json().await.unwrap();
    assert_eq!(who["principal"], "user:brad");
    assert_eq!(who["human"], true);

    // Start the run; find the approval as the human.
    let run = foreman_engine::trigger(&s.pool, "gated", json!({}), foreman_engine::TriggerOpts { by: "test".into(), ..Default::default() }).await.unwrap().run_id().unwrap();
    let mut approvals = Value::Null;
    for _ in 0..50 {
        approvals = c.get(format!("{}/api/v1/approvals", s.url)).header("cookie", &cookie).send().await.unwrap().json().await.unwrap();
        if approvals.as_array().is_some_and(|a| !a.is_empty()) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let id = approvals[0]["id"].as_str().unwrap().to_owned();
    let page = c.get(format!("{}/approvals/{id}", s.url)).header("cookie", &cookie).send().await.unwrap().text().await.unwrap();
    assert!(page.contains("Merge?") && page.contains("PR #7"), "{page}");
    assert!(page.contains(r#"value="merge""#), "{page}");
    let csrf = page.split(r#"name="csrf" value=""#).nth(1).unwrap().split('"').next().unwrap().to_owned();

    // CSRF is enforced on the form.
    let r = c.post(format!("{}/ui/approvals/{id}", s.url)).header("cookie", &cookie).form(&[("csrf", "nope"), ("action", "merge")]).send().await.unwrap();
    assert_eq!(r.status(), 403);
    let r = c.post(format!("{}/ui/approvals/{id}", s.url)).header("cookie", &cookie).form(&[("csrf", csrf.as_str()), ("action", "merge"), ("note", "lgtm")]).send().await.unwrap();
    assert_eq!(r.status(), 303, "{}", r.text().await.unwrap());
    assert_eq!(s.wait(&run.to_string()).await, "succeeded");
    let out: Value = sqlx::query_scalar("SELECT output FROM steps WHERE run_id = $1 AND step_id = 'ask'").bind(run).fetch_one(&s.pool).await.unwrap();
    assert_eq!(out["by"], "user:brad");
    assert_eq!(out["note"], "lgtm");

    // The run page renders with the live log hook.
    let page = c.get(format!("{}/runs/{run}", s.url)).header("cookie", &cookie).send().await.unwrap().text().await.unwrap();
    assert!(page.contains("EventSource") && page.contains("succeeded"), "{page}");

    // Operators can't manage tokens; logout ends the session.
    let r = c.get(format!("{}/tokens", s.url)).header("cookie", &cookie).send().await.unwrap();
    assert_eq!(r.status(), 403);
    c.get(format!("{}/auth/logout", s.url)).header("cookie", &cookie).send().await.unwrap();
    let r = c.get(format!("{}/api/v1/whoami", s.url)).header("cookie", &cookie).send().await.unwrap();
    assert_eq!(r.status(), 401);
    s.stop();
}

/// Minimal MCP streamable-HTTP client: JSON-RPC over POST, responses as
/// JSON or SSE.
struct Mcp {
    c: reqwest::Client,
    url: String,
    token: String,
    session: Option<String>,
    id: u64,
}

impl Mcp {
    async fn call(&mut self, method: &str, params: Value) -> Value {
        self.id += 1;
        let mut req = self
            .c
            .post(&self.url)
            .bearer_auth(&self.token)
            .header("accept", "application/json, text/event-stream")
            .json(&json!({"jsonrpc": "2.0", "id": self.id, "method": method, "params": params}));
        if let Some(s) = &self.session {
            req = req.header("mcp-session-id", s);
        }
        let r = req.send().await.unwrap();
        assert!(r.status().is_success(), "{method}: {}", r.status());
        if let Some(s) = r.headers().get("mcp-session-id") {
            self.session = Some(s.to_str().unwrap().to_owned());
        }
        let text = r.text().await.unwrap();
        let json = text.lines().filter_map(|l| l.strip_prefix("data:")).map(str::trim).find(|d| d.starts_with('{')).map_or(text.clone(), str::to_owned);
        serde_json::from_str(&json).unwrap_or_else(|e| panic!("{method}: {e}: {text}"))
    }

    async fn init(&mut self) {
        let r = self.call("initialize", json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "0"}})).await;
        assert!(r["result"]["serverInfo"].is_object(), "{r}");
        let mut req = self.c.post(&self.url).bearer_auth(&self.token).header("accept", "application/json, text/event-stream").json(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"}));
        if let Some(s) = &self.session {
            req = req.header("mcp-session-id", s);
        }
        req.send().await.unwrap();
    }

    async fn tool(&mut self, name: &str, args: Value) -> Value {
        let r = self.call("tools/call", json!({"name": name, "arguments": args})).await;
        r["result"]["structuredContent"].clone()
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_external_and_run_gateway() {
    let s = server!(false);
    s.register(HELLO).await;
    let tok = s.token(&["workflow:*:read", "workflow:*:trigger", "workflow:*:register", "run:*:read"]).await;
    let mut m = Mcp { c: client(), url: format!("{}/mcp", s.url), token: tok, session: None, id: 0 };
    m.init().await;
    let tools = m.call("tools/list", json!({})).await;
    let names: Vec<&str> = tools["result"]["tools"].as_array().unwrap().iter().filter_map(|t| t["name"].as_str()).collect();
    for want in ["list_workflows", "trigger_workflow", "wait_run", "validate_workflow", "register_workflow", "workflow_schema"] {
        assert!(names.contains(&want), "{names:?}");
    }
    let v = m.tool("validate_workflow", json!({"yaml": "name: x\nsteps:\n  - {id: a, kind: bogus.kind}\n"})).await;
    assert_eq!(v["valid"], false);
    assert!(v["errors"].as_str().unwrap().contains("unknown step kind"), "{v}");
    let r = m.tool("register_workflow", json!({"yaml": "name: from-mcp\nsteps:\n  - {id: a, kind: transform, with: {value: 7}}\n"})).await;
    assert_eq!(r["version"], 1, "{r}");
    let out = m.tool("trigger_workflow", json!({"name": "from-mcp"})).await;
    assert_eq!(out["outcome"], "started", "{out}");
    let run = out["run_id"].as_str().unwrap().to_owned();
    let w = m.tool("wait_run", json!({"run_id": run, "timeout_sec": 30})).await;
    assert_eq!(w["status"], "succeeded", "{w}");
    assert_eq!(w["run"]["steps"][0]["output"], 7);

    // The run gateway: only with this run's agent token.
    let agent = s.token(&[&format!("run:{run}:agent")]).await;
    let mut g = Mcp { c: client(), url: format!("{}/agent-mcp/{run}", s.url), token: agent.clone(), session: None, id: 0 };
    g.init().await;
    let r = g.tool("report_progress", json!({"message": "halfway there"})).await;
    assert_eq!(r["ok"], true);
    let ctx = g.tool("get_run_context", json!({})).await;
    assert_eq!(ctx["workflow"], "from-mcp");
    g.tool("kv_set", json!({"key": "seen", "value": [1, 2]})).await;
    assert_eq!(g.tool("kv_get", json!({"key": "seen"})).await["value"], json!([1, 2]));
    let lines: Vec<String> = sqlx::query_scalar("SELECT line FROM run_log WHERE run_id = $1::uuid AND stream = 'progress'").bind(&run).fetch_all(&s.pool).await.unwrap();
    assert_eq!(lines, ["halfway there"]);
    let other = Uuid::new_v4();
    let r = client().post(format!("{}/agent-mcp/{other}", s.url)).bearer_auth(&agent).header("accept", "application/json, text/event-stream").json(&json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})).send().await.unwrap();
    assert_eq!(r.status(), 401, "a run token only opens its own run's gateway");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn trusted_issuer_tokens_map_to_fixed_scopes() {
    // A stand-in for Forgejo Actions' OIDC issuer: foreman's own Issuer type
    // signs, a tiny server publishes discovery + JWKS.
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let iss_url = format!("http://{}", l.local_addr().unwrap());
    let keydir = tempfile::tempdir().unwrap();
    let icfg: foreman_worker::issuer::IssuerConfig = serde_json::from_value(json!({"key_file": keydir.path().join("k.pem")})).unwrap();
    let issuer = Arc::new(foreman_worker::issuer::Issuer::load(&icfg, &iss_url).unwrap());
    let (d, k) = (issuer.discovery(), issuer.jwks());
    let app = axum::Router::new()
        .route("/.well-known/openid-configuration", get(move || { let d = d.clone(); async move { Json(d) } }))
        .route("/.well-known/jwks.json", get(move || { let k = k.clone(); async move { Json(k) } }));
    tokio::spawn(async move { axum::serve(l, app).await.unwrap() });

    let iss2 = iss_url.clone();
    let s = server!(false, move |_, cfg| {
        cfg.trusted_issuers = serde_json::from_value(json!([{
            "name": "forgejo-ci", "issuer": iss2, "audience": "foreman",
            "claims": {"repository": "bcnelson/nix-config", "ref": "refs/heads/main", "workflow": ["update.yml", "Bump flake.lock"]},
            "scopes": ["workflow:hello:trigger"]
        }]))
        .unwrap();
    });
    s.register(HELLO).await;
    s.register("name: other\nsteps:\n  - {id: a, kind: noop}\n").await;
    let mint = |aud: &str, repo: &str| {
        let mut c = serde_json::Map::new();
        c.insert("repository".into(), json!(repo));
        c.insert("ref".into(), json!("refs/heads/main"));
        c.insert("workflow".into(), json!("update.yml"));
        issuer.mint(aud, "repo:bcnelson/nix-config:ref:refs/heads/main", c).unwrap()
    };
    let c = client();
    let post = |wf: &str, tok: String| c.post(format!("{}/api/v1/workflows/{wf}/trigger", s.url)).bearer_auth(tok).json(&json!({"input": {"who": "ci"}})).send();

    let r = post("hello", mint("foreman", "bcnelson/nix-config")).await.unwrap();
    assert_eq!(r.status(), 200);
    let out: Value = r.json().await.unwrap();
    assert_eq!(out["outcome"], "started", "{out}");
    let by: String = sqlx::query_scalar("SELECT triggered_by FROM runs WHERE id = $1::uuid").bind(out["run_id"].as_str().unwrap()).fetch_one(&s.pool).await.unwrap();
    assert_eq!(by, "token:oidc:forgejo-ci");

    assert_eq!(post("hello", mint("foreman", "someone/else")).await.unwrap().status(), 401, "claim rule");
    assert_eq!(post("hello", mint("not-foreman", "bcnelson/nix-config")).await.unwrap().status(), 401, "audience");
    assert_eq!(post("other", mint("foreman", "bcnelson/nix-config")).await.unwrap().status(), 403, "fixed scopes");
    s.stop();
}
