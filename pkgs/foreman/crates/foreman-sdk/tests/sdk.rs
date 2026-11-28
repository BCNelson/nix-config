//! An SDK worker end to end: a builder-defined workflow whose Rust step
//! checkpoints, sleeps (suspending), spawns a YAML child and waits for it.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use foreman_sdk::{Sdk, Workflow, json};
use foreman_store::sqlx;

#[tokio::test(flavor = "multi_thread")]
async fn sdk_step_is_durable() {
    let Ok(admin_url) = std::env::var("FOREMAN_TEST_DATABASE_URL") else { return };
    let admin = foreman_store::connect(&admin_url, 1).await.unwrap();
    let db = format!("t_{}", uuid::Uuid::new_v4().simple());
    sqlx::query(sqlx::AssertSqlSafe(format!("CREATE DATABASE {db}"))).execute(&admin).await.unwrap();
    let (head, q) = admin_url.split_once('?').unwrap();
    let url = format!("{}/{db}?{q}", head.rsplit_once('/').unwrap().0);
    let pool = foreman_store::connect(&url, 10).await.unwrap();
    foreman_store::migrate(&pool).await.unwrap();

    // A YAML child that the Rust step spawns.
    let child = Workflow::from_yaml("name: square\nsteps:\n  - {id: sq, kind: transform, with: {value: \"{{ input.n * input.n }}\"}}\n").unwrap();
    foreman_store::register_workflow(&pool, &child, "test").await.unwrap();

    let expensive = Arc::new(AtomicUsize::new(0));
    let executions = Arc::new(AtomicUsize::new(0));
    let sdk = Sdk::new("demo");
    let wf = Workflow::builder("durable")
        .step("calc", &sdk.kind("calc")).with("n", "{{ input.n }}").done()
        .step("after", "transform").needs(&["calc"]).with("value", "{{ steps.calc.output.squared + 1 }}").done()
        .build()
        .unwrap();
    let (e2, x2) = (expensive.clone(), executions.clone());
    let sdk = sdk.workflow(wf).step("calc", move |ctx, input| {
        let (e, x) = (e2.clone(), x2.clone());
        async move {
            x.fetch_add(1, Ordering::SeqCst);
            let n: i64 = ctx
                .checkpoint("expensive", || async {
                    e.fetch_add(1, Ordering::SeqCst);
                    Ok(input["n"].as_i64().unwrap())
                })
                .await?;
            ctx.sleep(Duration::from_secs(1)).await?;
            let child = ctx.spawn("square", json!({ "n": n })).await?;
            let done = ctx.wait_run(child).await?;
            Ok(json!({ "squared": done["steps"]["sq"], "child": child }))
        }
    });

    let stop = tokio_util::sync::CancellationToken::new();
    let (estop, rx) = tokio::sync::watch::channel(false);
    tokio::spawn(foreman_engine::run_engine(pool.clone(), Default::default(), rx));
    let mut cfg = foreman_sdk::Config::default();
    let tmp = tempfile::tempdir().unwrap();
    cfg.worker.workspaces_dir = tmp.path().to_owned();
    tokio::spawn(sdk.run(pool.clone(), cfg, stop.clone()));
    tokio::time::sleep(Duration::from_millis(500)).await; // registration

    let run = foreman_engine::trigger(&pool, "durable", json!({"n": 7}), foreman_engine::TriggerOpts { by: "test".into(), ..Default::default() })
        .await
        .unwrap()
        .run_id()
        .unwrap();
    // While sleeping, the step is waiting and its task is back in the queue.
    let mut saw_suspended = false;
    for _ in 0..300 {
        let (st, task): (String, Option<String>) = sqlx::query_as(
            "SELECT s.status::text, (SELECT status::text FROM tasks WHERE run_id = s.run_id AND step_id = 'calc' ORDER BY id DESC LIMIT 1)
             FROM steps s WHERE s.run_id = $1 AND s.step_id = 'calc'",
        )
        .bind(run)
        .fetch_optional(&pool)
        .await
        .unwrap()
        .unwrap_or(("pending".into(), None));
        if st == "waiting" && task.as_deref() == Some("queued") {
            saw_suspended = true;
        }
        let rs: String = sqlx::query_scalar("SELECT status::text FROM runs WHERE id = $1").bind(run).fetch_one(&pool).await.unwrap();
        if rs == "succeeded" {
            break;
        }
        assert_ne!(rs, "failed");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let after: serde_json::Value = sqlx::query_scalar("SELECT output FROM steps WHERE run_id = $1 AND step_id = 'after'").bind(run).fetch_one(&pool).await.unwrap();
    assert_eq!(after, 50, "7*7 + 1");
    assert!(saw_suspended, "the step suspended (slot freed) while sleeping");
    assert_eq!(expensive.load(Ordering::SeqCst), 1, "checkpointed work ran once");
    assert!(executions.load(Ordering::SeqCst) >= 3, "the body re-ran after each suspend");
    let source: String = sqlx::query_scalar("SELECT source FROM workflows WHERE name = 'durable'").fetch_one(&pool).await.unwrap();
    assert_eq!(source, "worker:demo");
    stop.cancel();
    let _ = estop.send(true);
}
