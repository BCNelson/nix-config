//! End-to-end engine + worker behaviour against a real Postgres.
//! Run with FOREMAN_TEST_DATABASE_URL set (skipped otherwise).

mod common;

use std::time::Duration;

use foreman_engine::TriggerOutcome;
use foreman_store::sqlx;
use serde_json::json;

#[tokio::test(flavor = "multi_thread")]
async fn shell_dag_with_templates() {
    let h = harness!();
    h.register(
        r#"
name: hello
steps:
  - id: greet
    kind: shell.run
    with: {cmd: "echo hello {{ input.who }}"}
  - id: shout
    kind: shell.run
    needs: [greet]
    with: {cmd: "echo '{{ steps.greet.output.stdout }}' | tr a-z A-Z"}
  - id: shape
    kind: transform
    needs: [shout]
    with: {value: {loud: "{{ steps.shout.output.stdout }}", n: "{{ input.n }}"}}
"#,
    )
    .await;
    let run = h.start("hello", json!({"who": "world", "n": 3})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let s = h.steps(run).await;
    assert_eq!(s["greet"]["output"]["stdout"], "hello world");
    assert_eq!(s["shape"]["output"], json!({"loud": "HELLO WORLD", "n": 3}));
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn retries_with_backoff() {
    let h = harness!();
    // Fails on the first attempt, succeeds on the second (state in the workspace).
    h.register(
        r#"
name: flaky
steps:
  - id: try
    kind: shell.run
    retry: {max_attempts: 3, backoff: 100ms}
    with: {cmd: "if [ -f marker ]; then echo ok; else touch marker; exit 1; fi"}
"#,
    )
    .await;
    let run = h.start("flaky", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    assert_eq!(h.step(run, "try").await["attempt"], 2);
    assert!(h.log(run).await.contains("attempt 1 failed"));
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn conditions_skips_and_joins() {
    let h = harness!();
    h.register(
        r#"
name: branches
steps:
  - {id: start, kind: noop}
  - {id: left, kind: noop, needs: [start], if: "input.go == 'left'"}
  - {id: right, kind: noop, needs: [start], if: "input.go == 'right'"}
  - {id: after_left, kind: noop, needs: [left]}
  - id: join
    kind: transform
    needs: [after_left, right]
    if: "steps.after_left.status == 'completed' || steps.right.status == 'completed'"
    with: {expr: "steps.left.status"}
"#,
    )
    .await;
    let run = h.start("branches", json!({"go": "right"})).await;
    assert_eq!(h.finish(run).await, "succeeded");
    let s = h.steps(run).await;
    assert_eq!(s["left"]["status"], "skipped");
    assert_eq!(s["after_left"]["status"], "skipped", "skip propagates without if");
    assert_eq!(s["right"]["status"], "completed");
    assert_eq!(s["join"]["status"], "completed");
    assert_eq!(s["join"]["output"], "skipped");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn loop_back_feeds_back_until_green() {
    let h = harness!();
    // `fix` increments a counter; `verify` passes once it reaches 3.
    h.register(
        r#"
name: loopy
steps:
  - id: fix
    kind: shell.run
    with: {cmd: "n=$(cat count 2>/dev/null || echo 0); echo $((n+1)) > count; echo 'feedback={% if feedback.fix %}{{ feedback.fix.error.message }}{% else %}none{% endif %}'"}
  - id: verify
    kind: shell.run
    needs: [fix]
    loop_back: {to: fix, max_iters: 5}
    with: {cmd: "test $(cat count) -ge 3"}
"#,
    )
    .await;
    let run = h.start("loopy", json!({})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let s = h.steps(run).await;
    assert_eq!(s["verify"]["iteration"], 2, "two loop-backs");
    assert!(s["fix"]["output"]["stdout"].as_str().unwrap().contains("command exited 1"), "{s:#}");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn loop_back_gives_up_after_max_iters() {
    let h = harness!();
    h.register(
        r#"
name: hopeless
steps:
  - {id: fix, kind: noop}
  - {id: verify, kind: shell.run, needs: [fix], loop_back: {to: fix, max_iters: 2}, with: {cmd: "false"}}
on_failure:
  - {id: report, kind: transform, with: {value: "gave up after {{ steps.verify.iteration }}"}}
"#,
    )
    .await;
    let run = h.start("hopeless", json!({})).await;
    assert_eq!(h.finish(run).await, "failed");
    let s = h.steps(run).await;
    assert_eq!(s["verify"]["iteration"], 2);
    assert_eq!(s["report"]["status"], "completed");
    assert_eq!(s["report"]["output"], "gave up after 2");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn failure_cancels_rest_and_runs_on_failure() {
    let h = harness!();
    h.register(
        r#"
name: breaks
steps:
  - {id: boom, kind: shell.run, with: {cmd: "echo bad >&2; exit 3"}}
  - {id: slow, kind: shell.run, with: {cmd: "sleep 30"}}
  - {id: never, kind: noop, needs: [boom]}
on_failure:
  - {id: cleanup, kind: transform, with: {value: "{{ steps.boom.error.message }}"}}
"#,
    )
    .await;
    let run = h.start("breaks", json!({})).await;
    assert_eq!(h.finish(run).await, "failed");
    let s = h.steps(run).await;
    assert_eq!(s["never"]["status"], "cancelled");
    assert_eq!(s["slow"]["status"], "cancelled");
    assert_eq!(s["cleanup"]["output"], "command exited 3");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn timeout_fails_the_attempt() {
    let h = harness!();
    h.register("name: slow\nsteps:\n  - {id: s, kind: shell.run, timeout: 500ms, with: {cmd: \"sleep 20\"}}\n").await;
    let run = h.start("slow", json!({})).await;
    assert_eq!(h.finish(run).await, "failed");
    assert!(h.step(run, "s").await["error"]["message"].as_str().unwrap().contains("timed out"));
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cancel_kills_running_step() {
    let h = harness!();
    h.register("name: long\nsteps:\n  - {id: s, kind: shell.run, with: {cmd: \"echo started; sleep 60\"}}\n").await;
    let run = h.start("long", json!({})).await;
    // Wait until it is actually running.
    for _ in 0..100 {
        if h.step(run, "s").await["status"] == "running" {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(foreman_engine::cancel_run(&h.pool, run, "test").await.unwrap());
    assert_eq!(h.finish(run).await, "cancelled");
    // The worker notices on its next heartbeat and reports.
    tokio::time::sleep(Duration::from_secs(12)).await;
    let leased: i64 = sqlx::query_scalar("SELECT count(*) FROM tasks WHERE run_id = $1 AND status = 'leased'").bind(run).fetch_one(&h.pool).await.unwrap();
    assert_eq!(leased, 0, "the cancelled task must not stay leased");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn approval_wait_frees_slot_and_resumes() {
    let h = harness!();
    h.register(
        r#"
name: gated
steps:
  - id: ask
    kind: wait.approval
    with: {title: "ship it?", form: {action: [merge, close]}, timeout: 1h}
  - {id: merge, kind: noop, needs: [ask], if: "steps.ask.output.action == 'merge'"}
  - {id: close, kind: noop, needs: [ask], if: "steps.ask.output.action == 'close'"}
"#,
    )
    .await;
    let run = h.start("gated", json!({})).await;
    h.wait_status(run, &["running"], 10).await;
    let mut approvals = vec![];
    for _ in 0..50 {
        approvals = foreman_engine::open_approvals(&h.pool, None).await.unwrap();
        if !approvals.is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(approvals.len(), 1);
    assert_eq!(h.step(run, "ask").await["status"], "waiting");
    // No task holds a worker slot while waiting.
    let tasks: i64 = sqlx::query_scalar("SELECT count(*) FROM tasks WHERE run_id = $1").bind(run).fetch_one(&h.pool).await.unwrap();
    assert_eq!(tasks, 0);
    let bad = foreman_engine::resolve_approval(&h.pool, approvals[0].id, json!({"action": "yolo"}), "user:me").await;
    assert!(bad.is_err());
    foreman_engine::resolve_approval(&h.pool, approvals[0].id, json!({"action": "merge", "note": "lgtm"}), "user:me").await.unwrap();
    assert_eq!(h.finish(run).await, "succeeded");
    let s = h.steps(run).await;
    assert_eq!(s["ask"]["output"]["by"], "user:me");
    assert_eq!(s["merge"]["status"], "completed");
    assert_eq!(s["close"]["status"], "skipped");
    h.shutdown().await;
}

/// A review on the forge answers a `wait.approval` that names the PR: a
/// stranger's approval and one of an older push don't count, the owner's
/// approval of the head commit does.
#[tokio::test(flavor = "multi_thread")]
async fn forge_review_resolves_approval() {
    use axum::{Json, Router, extract::State, routing::get};
    use std::sync::{Arc, Mutex};
    type Reviews = Arc<Mutex<Vec<serde_json::Value>>>;
    let reviews: Reviews = Arc::new(Mutex::new(vec![
        json!({"user": {"login": "rando"}, "state": "APPROVED", "commit_id": "head1", "body": ""}),
        json!({"user": {"login": "boss"}, "state": "APPROVED", "commit_id": "old0", "body": ""}),
    ]));
    let app = Router::new()
        .route("/api/v1/repos/o/r/pulls/7", get(|| async { Json(json!({"state": "open", "merged": false, "head": {"sha": "head1"}})) }))
        .route("/api/v1/repos/o/r/pulls/7/reviews", get(|State(r): State<Reviews>| async move { Json(json!(*r.lock().unwrap())) }))
        .with_state(reviews.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

    let h = harness!();
    h.register(&format!(
        r#"
name: forge-gated
steps:
  - id: ask
    kind: wait.approval
    with:
      form: {{action: [merge, revise, close]}}
      timeout: 1h
      forge: {{url: "{url}", repo: o/r, pr: "{{{{ input.pr }}}}", approvers: [boss]}}
  - {{id: merge, kind: noop, needs: [ask], if: "steps.ask.output.action == 'merge'"}}
"#
    ))
    .await;
    let run = h.start("forge-gated", json!({"pr": 7})).await;
    h.wait_status(run, &["running"], 10).await;
    // Several polls see only reviews that don't count.
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(h.step(run, "ask").await["status"], "waiting");
    reviews.lock().unwrap().push(json!({"user": {"login": "boss"}, "state": "APPROVED", "commit_id": "head1", "body": "ship it"}));
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    let s = h.steps(run).await;
    assert_eq!(s["ask"]["output"]["action"], "merge");
    assert_eq!(s["ask"]["output"]["by"], "forge:boss");
    assert_eq!(s["ask"]["output"]["note"], "ship it");
    assert_eq!(s["merge"]["status"], "completed");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn approval_timeout_fails() {
    let h = harness!();
    h.register("name: ignored\nsteps:\n  - {id: ask, kind: wait.approval, with: {timeout: 1s}}\n").await;
    let run = h.start("ignored", json!({})).await;
    assert_eq!(h.finish(run).await, "failed");
    assert_eq!(h.step(run, "ask").await["error"]["timed_out"], true);
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn events_cached_and_live() {
    let h = harness!();
    h.register(
        r#"
name: listener
steps:
  - {id: a, kind: wait.event, with: {key: deploy, filter: "event.host == 'romeo'", timeout: 30s}}
"#,
    )
    .await;
    // Emitted after the run starts but before the wait opens: still matches
    // because events are cached.
    let run = h.start("listener", json!({})).await;
    foreman_engine::emit_event(&h.pool, "deploy", json!({"host": "whiskey"}), "test").await.unwrap();
    foreman_engine::emit_event(&h.pool, "deploy", json!({"host": "romeo", "sha": "abc"}), "test").await.unwrap();
    assert_eq!(h.finish(run).await, "succeeded");
    assert_eq!(h.step(run, "a").await["output"]["event"]["sha"], "abc");

    // And a live one, emitted while the wait is open.
    let run = h.start("listener", json!({})).await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(h.step(run, "a").await["status"], "waiting");
    let n = foreman_engine::emit_event(&h.pool, "deploy", json!({"host": "romeo", "sha": "def"}), "test").await.unwrap();
    assert_eq!(n, 1);
    assert_eq!(h.finish(run).await, "succeeded");
    assert_eq!(h.step(run, "a").await["output"]["event"]["sha"], "def");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn sleep_and_kv() {
    let h = harness!();
    h.register(
        r#"
name: stateful
steps:
  - {id: get, kind: kv.get, with: {key: counter, default: 0}}
  - {id: nap, kind: wait.sleep, needs: [get], with: {duration: 1s}}
  - {id: put, kind: kv.set, needs: [nap], with: {key: counter, value: "{{ steps.get.output.value + 1 }}"}}
"#,
    )
    .await;
    for want in [1, 2] {
        let run = h.start("stateful", json!({})).await;
        assert_eq!(h.finish(run).await, "succeeded");
        assert_eq!(h.step(run, "put").await["output"]["value"], want);
    }
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn singleton_skip_and_signal() {
    let h = harness!();
    h.register(
        r#"
name: solo
singleton: {key: "'only'", on_conflict: signal}
steps:
  - {id: wait, kind: wait.event, with: {key: "go", timeout: 30s}}
  - {id: seen, kind: transform, needs: [wait], with: {expr: "size(signals)"}}
"#,
    )
    .await;
    let first = h.start("solo", json!({})).await;
    let second = h.trigger("solo", json!({"extra": 1})).await;
    assert_eq!(second, TriggerOutcome::Signalled { run_id: first });
    foreman_engine::emit_event(&h.pool, "go", json!({}), "test").await.unwrap();
    assert_eq!(h.finish(first).await, "succeeded");
    assert_eq!(h.step(first, "seen").await["output"], 1);
    // Once finished, a new trigger starts a new run.
    assert!(matches!(h.trigger("solo", json!({})).await, TriggerOutcome::Started { .. }));
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn concurrency_queues_per_key() {
    let h = harness!();
    h.register(
        r#"
name: serial
concurrency: {key: "input.repo", max: 1}
steps:
  - {id: work, kind: shell.run, with: {cmd: "sleep 1"}}
"#,
    )
    .await;
    let a = h.start("serial", json!({"repo": "x"})).await;
    let b = h.start("serial", json!({"repo": "x"})).await;
    let c = h.start("serial", json!({"repo": "y"})).await;
    h.wait_status(a, &["running"], 10).await;
    h.wait_status(c, &["running", "succeeded"], 10).await;
    assert_eq!(h.status(b).await, "queued", "same key waits");
    for r in [a, b, c] {
        assert_eq!(h.finish(r).await, "succeeded");
    }
    let (a_end, b_start): (chrono::DateTime<chrono::Utc>, chrono::DateTime<chrono::Utc>) = sqlx::query_as(
        "SELECT (SELECT finished_at FROM runs WHERE id = $1), (SELECT started_at FROM runs WHERE id = $2)",
    )
    .bind(a)
    .bind(b)
    .fetch_one(&h.pool)
    .await
    .unwrap();
    assert!(b_start >= a_end, "b started only after a finished");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cancel_in_progress_strategy() {
    let h = harness!();
    h.register(
        r#"
name: newest
concurrency: {key: "'k'", strategy: cancel_in_progress}
steps:
  - {id: work, kind: shell.run, with: {cmd: "sleep 20"}}
"#,
    )
    .await;
    let a = h.start("newest", json!({})).await;
    h.wait_status(a, &["running"], 10).await;
    let b = h.start("newest", json!({})).await;
    assert_eq!(h.status(a).await, "cancelled");
    h.wait_status(b, &["running"], 10).await;
    foreman_engine::cancel_run(&h.pool, b, "test").await.unwrap();
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn debounce_coalesces_triggers() {
    let h = harness!();
    h.register(
        r#"
name: bouncy
debounce: {key: "input.pr", window: 1s}
steps:
  - {id: last, kind: transform, with: {value: "{{ input.push }}"}}
"#,
    )
    .await;
    let a = h.start("bouncy", json!({"pr": 1, "push": 1})).await;
    let b = h.trigger("bouncy", json!({"pr": 1, "push": 2})).await;
    assert_eq!(b, TriggerOutcome::Debounced { run_id: a });
    assert_eq!(h.status(a).await, "queued");
    assert_eq!(h.finish(a).await, "succeeded");
    assert_eq!(h.step(a, "last").await["output"], 2, "latest input wins");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn dedup_key_returns_same_run() {
    let h = harness!();
    h.register("name: once\nsteps:\n  - {id: a, kind: noop}\n").await;
    let opts = || foreman_engine::TriggerOpts { by: "test".into(), dedup_key: Some("k1".into()), ..Default::default() };
    let a = foreman_engine::trigger(&h.pool, "once", json!({}), opts()).await.unwrap();
    let b = foreman_engine::trigger(&h.pool, "once", json!({}), opts()).await.unwrap();
    assert_eq!(b, TriggerOutcome::Deduplicated { run_id: a.run_id().unwrap() });
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cron_fires_once_per_slot() {
    let h = harness!();
    h.register("name: ticker\ntriggers: [{cron: {schedule: \"* * * * * *\"}}]\nsteps:\n  - {id: a, kind: noop}\n").await;
    // Every second; under a loaded test machine ticks can be slow, so wait
    // for two fires rather than a fixed time.
    let mut n = 0;
    for _ in 0..150 {
        n = sqlx::query_scalar::<_, i64>("SELECT count(*) FROM runs").fetch_one(&h.pool).await.unwrap();
        if n >= 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(n >= 2, "cron should have fired twice (got {n})");
    let (n, distinct): (i64, i64) = sqlx::query_as("SELECT count(*), count(DISTINCT dedup_key) FROM runs").fetch_one(&h.pool).await.unwrap();
    assert_eq!(n, distinct, "one run per fire time");
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn spawn_child_and_wait() {
    let h = harness!();
    h.register("name: child\nsteps:\n  - {id: double, kind: transform, with: {value: \"{{ input.n * 2 }}\"}}\n").await;
    h.register(
        r#"
name: parent
steps:
  - {id: kid, kind: workflow.spawn, with: {workflow: child, input: {n: "{{ input.n }}"}}}
  - {id: use, kind: transform, needs: [kid], with: {value: "{{ steps.kid.output.steps.double + 1 }}"}}
"#,
    )
    .await;
    let run = h.start("parent", json!({"n": 20})).await;
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    assert_eq!(h.step(run, "use").await["output"], 41);
    h.shutdown().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn dead_worker_lease_expires_and_task_retries() {
    let Some(mut h) = common::Harness::without_worker(|_, _| {}).await else { return };
    h.register("name: crashy\nsteps:\n  - {id: a, kind: shell.run, retry: {max_attempts: 2, backoff: 100ms}, with: {cmd: \"echo fine\"}}\n").await;
    let run = h.start("crashy", json!({})).await;
    // A "ghost" worker claims the task with a 1s lease and dies.
    let mut claimed = 0;
    for _ in 0..100 {
        claimed = sqlx::query(
            "UPDATE tasks SET status = 'leased', lease_owner = 'ghost', lease_expires_at = now() + interval '1 second'
             WHERE run_id = $1 AND status = 'queued'",
        )
        .bind(run)
        .execute(&h.pool)
        .await
        .unwrap()
        .rows_affected();
        if claimed > 0 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(claimed, 1);
    h.start_worker();
    assert_eq!(h.finish(run).await, "succeeded", "{}", h.log(run).await);
    assert_eq!(h.step(run, "a").await["attempt"], 2);
    assert!(h.log(run).await.contains("lease expired"));
    h.shutdown().await;
}
