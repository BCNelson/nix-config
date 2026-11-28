//! Advancing one run: apply worker outcomes, evaluate loop-backs, decide
//! which steps are ready (or skipped), dispatch them, and finish the run.

use std::collections::HashMap;
use std::time::Duration;

use chrono::Utc;
use foreman_core::expr::{eval_bool, eval_cel, render_value};
use foreman_core::{Step, Workflow};
use foreman_store::{StepRow, TaskRow};
use serde_json::{Map, Value, json};
use sqlx::{PgPool, Postgres, Row, Transaction};
use uuid::Uuid;

use crate::{EngineConfig, EngineError, Result, parse_duration};

/// Kinds the engine runs itself.
pub const LOCAL_KINDS: &[&str] = &[
    "noop",
    "transform",
    "wait.sleep",
    "wait.approval",
    "wait.event",
    "event.emit",
    "workflow.spawn",
    "kv.get",
    "kv.set",
];

const TERMINAL: &[&str] = &["completed", "failed", "skipped", "cancelled"];

fn is_terminal(s: &str) -> bool {
    TERMINAL.contains(&s)
}

/// Strip an `@N` version suffix.
pub(crate) fn base_kind(kind: &str) -> &str {
    kind.split_once('@').map_or(kind, |(k, _)| k)
}

pub(crate) struct RunState {
    pub id: Uuid,
    pub workflow: String,
    pub status: String,
    pub input: Value,
    pub context: Value,
    pub triggered_by: String,
    pub created_at: chrono::DateTime<Utc>,
    pub start_after: chrono::DateTime<Utc>,
    pub concurrency_key: Option<String>,
    pub spec: Workflow,
}

/// The context templates and CEL see.
#[allow(clippy::too_many_arguments)]
pub fn build_context(
    run_id: Uuid,
    workflow: &str,
    input: &Value,
    context: &Value,
    triggered_by: &str,
    created_at: chrono::DateTime<Utc>,
    steps: &[StepRow],
    base_url: &str,
) -> Value {
    let mut s = Map::new();
    for st in steps {
        s.insert(
            st.step_id.clone(),
            json!({
                "status": st.status,
                "output": st.output.clone().unwrap_or(Value::Null),
                "error": st.error.clone().unwrap_or(Value::Null),
                "attempt": st.attempt,
                "iteration": st.iteration,
            }),
        );
    }
    json!({
        "input": input,
        "steps": s,
        "run": {
            "id": run_id.to_string(),
            "workflow": workflow,
            "date": created_at.format("%Y-%m-%d").to_string(),
            "created_at": created_at.to_rfc3339(),
            "triggered_by": triggered_by,
            "url": format!("{}/runs/{run_id}", base_url.trim_end_matches('/')),
        },
        "feedback": context.get("feedback").cloned().unwrap_or_else(|| json!({})),
        "signals": context.get("signals").cloned().unwrap_or_else(|| json!([])),
    })
}

/// Advance a run if it is dirty and nobody else holds it. Returns true if it
/// did any work.
pub async fn advance_run(pool: &PgPool, cfg: &EngineConfig, run_id: Uuid) -> Result<bool> {
    let mut tx = pool.begin().await?;
    let row = sqlx::query(
        "SELECT r.id, w.name, r.status::text AS status, r.input, r.context, r.triggered_by, r.created_at, r.start_after,
                r.workflow_id, r.concurrency_key, w.spec
         FROM runs r JOIN workflows w ON w.id = r.workflow_id
         WHERE r.id = $1 AND r.dirty FOR UPDATE OF r SKIP LOCKED",
    )
    .bind(run_id)
    .fetch_optional(&mut *tx)
    .await?;
    let Some(row) = row else { return Ok(false) };
    sqlx::query("UPDATE runs SET dirty = false WHERE id = $1").bind(run_id).execute(&mut *tx).await?;

    let spec: Workflow = serde_json::from_value(row.get("spec"))
        .map_err(|e| EngineError::Invalid(format!("stored spec does not parse: {e}")))?;
    let mut run = RunState {
        id: row.get("id"),
        workflow: row.get("name"),
        status: row.get("status"),
        input: row.get("input"),
        context: row.get("context"),
        triggered_by: row.get("triggered_by"),
        created_at: row.get("created_at"),
        start_after: row.get("start_after"),
        concurrency_key: row.get("concurrency_key"),
        spec,
    };

    if matches!(run.status.as_str(), "succeeded" | "failed" | "cancelled") {
        tx.commit().await?;
        return Ok(true);
    }
    if run.status == "queued" && !try_start(&mut tx, &run).await? {
        tx.commit().await?;
        return Ok(true);
    }
    run.status = "running".into();

    let mut notifications = Vec::new();
    // Each pass can unlock more steps (skips cascade, local steps complete
    // immediately); stop when a pass changes nothing.
    for _ in 0..1000 {
        if !advance_pass(&mut tx, cfg, &mut run, &mut notifications).await? {
            break;
        }
    }
    tx.commit().await?;
    for n in notifications {
        n.send(&cfg.notifier).await;
    }
    Ok(true)
}

/// A queued run starts once its start_after has passed and it is the oldest
/// queued run on a concurrency key with a free slot.
async fn try_start(tx: &mut Transaction<'_, Postgres>, run: &RunState) -> Result<bool> {
    if run.start_after > Utc::now() {
        return Ok(false);
    }
    if let (Some(c), Some(key)) = (&run.spec.concurrency, &run.concurrency_key) {
        let active: i64 = sqlx::query_scalar(
            "SELECT count(*) FROM runs WHERE concurrency_key = $1 AND status IN ('running', 'waiting')
             AND workflow_id IN (SELECT id FROM workflows WHERE name = $2)",
        )
        .bind(key)
        .bind(&run.workflow)
        .fetch_one(&mut **tx)
        .await?;
        let older: i64 = sqlx::query_scalar(
            "SELECT count(*) FROM runs WHERE concurrency_key = $1 AND status = 'queued' AND created_at < $2 AND id <> $3
             AND start_after <= now() AND workflow_id IN (SELECT id FROM workflows WHERE name = $4)",
        )
        .bind(key)
        .bind(run.created_at)
        .bind(run.id)
        .bind(&run.workflow)
        .fetch_one(&mut **tx)
        .await?;
        if active >= i64::from(c.max) || older > 0 {
            return Ok(false);
        }
    }
    sqlx::query("UPDATE runs SET status = 'running', started_at = now() WHERE id = $1")
        .bind(run.id)
        .execute(&mut **tx)
        .await?;
    for (section, steps) in [("main", &run.spec.steps), ("on_failure", &run.spec.on_failure)] {
        for s in steps {
            sqlx::query("INSERT INTO steps (run_id, step_id, section) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING")
                .bind(run.id)
                .bind(&s.id)
                .bind(section)
                .execute(&mut **tx)
                .await?;
        }
    }
    foreman_store::append_log(&mut **tx, run.id, None, "system", &["run started".into()]).await?;
    Ok(true)
}

pub(crate) struct Notification {
    title: String,
    message: String,
    click: Option<String>,
    actions: Vec<(String, String)>,
}

impl Notification {
    async fn send(&self, n: &crate::Notifier) {
        let actions: Vec<(&str, &str)> = self.actions.iter().map(|(a, b)| (a.as_str(), b.as_str())).collect();
        n.send(&self.title, &self.message, self.click.as_deref(), &actions).await;
    }
}

async fn advance_pass(
    tx: &mut Transaction<'_, Postgres>,
    cfg: &EngineConfig,
    run: &mut RunState,
    notes: &mut Vec<Notification>,
) -> Result<bool> {
    let mut changed = apply_outcomes(tx, run).await?;

    let steps = foreman_store::steps(&mut **tx, run.id).await?;
    let ctx = build_context(run.id, &run.workflow, &run.input, &run.context, &run.triggered_by, run.created_at, &steps, &cfg.base_url);
    let by_id: HashMap<&str, &StepRow> = steps.iter().map(|s| (s.step_id.as_str(), s)).collect();

    // Loop-backs: a finished step whose loop_back fires resets its target
    // and everything downstream.
    for st in &steps {
        if st.loop_checked || !matches!(st.status.as_str(), "completed" | "failed") {
            continue;
        }
        let Some(spec) = run.spec.step(&st.step_id) else { continue };
        mark_loop_checked(tx, run.id, &st.step_id).await?;
        changed = true;
        let Some(lb) = spec.loop_back.clone() else { continue };
        let fire = match &lb.when {
            Some(w) => eval_bool(w, &ctx).unwrap_or(false),
            None => st.status == "failed",
        };
        if fire && (st.iteration as u32) < lb.max_iters {
            loop_back(tx, run, st, &lb.to).await?;
            return Ok(true);
        }
    }

    let failed_main = steps.iter().any(|s| s.section == "main" && matches!(s.status.as_str(), "failed"));
    let in_failure = run.context.get("failed").and_then(Value::as_bool).unwrap_or(false);
    if failed_main && !in_failure {
        let first = steps.iter().find(|s| s.section == "main" && s.status == "failed").expect("failed step");
        let err = json!({ "step": first.step_id, "error": first.error });
        sqlx::query("UPDATE runs SET context = jsonb_set(context, '{failed}', 'true'), error = $2 WHERE id = $1")
            .bind(run.id)
            .bind(&err)
            .execute(&mut **tx)
            .await?;
        run.context["failed"] = json!(true);
        let main: Vec<String> = run.spec.steps.iter().map(|s| s.id.clone()).collect();
        crate::trigger::stop_steps(tx, run.id, Some(&main), "an earlier step failed").await?;
        foreman_store::append_log(&mut **tx, run.id, None, "system", &[format!("step {} failed; running on_failure", first.step_id)]).await?;
        notes.push(Notification {
            title: format!("foreman: {} failed", run.workflow),
            message: format!("step {} failed: {}", first.step_id, short_error(&first.error)),
            click: Some(run_url(cfg, run.id)),
            actions: vec![],
        });
        return Ok(true);
    }

    let active_section = if in_failure { "on_failure" } else { "main" };
    for st in steps.iter().filter(|s| s.section == active_section && s.status == "pending") {
        let Some(spec) = run.spec.step(&st.step_id) else { continue };
        let needs: Vec<&StepRow> = spec.needs.iter().filter_map(|n| by_id.get(n.as_str()).copied()).collect();
        if !needs.iter().all(|n| is_terminal(&n.status)) {
            continue;
        }
        changed = true;
        if needs.iter().any(|n| matches!(n.status.as_str(), "failed" | "cancelled")) {
            set_step(tx, run.id, &st.step_id, "cancelled", None, Some(json!({"message": "a needed step did not complete"}))).await?;
            continue;
        }
        match &spec.condition {
            None if needs.iter().any(|n| n.status == "skipped") => {
                set_step(tx, run.id, &st.step_id, "skipped", None, None).await?;
                continue;
            }
            Some(cond) => match eval_bool(cond, &ctx) {
                Ok(true) => {}
                Ok(false) => {
                    set_step(tx, run.id, &st.step_id, "skipped", None, None).await?;
                    continue;
                }
                Err(e) => {
                    set_step(tx, run.id, &st.step_id, "failed", None, Some(json!({"message": e.to_string()}))).await?;
                    continue;
                }
            },
            None => {}
        }
        let rendered = match render_value(&Value::Object(spec.with.clone().into_iter().collect()), &ctx) {
            Ok(v) => v,
            Err(e) => {
                set_step(tx, run.id, &st.step_id, "failed", None, Some(json!({"message": e.to_string()}))).await?;
                continue;
            }
        };
        dispatch(tx, cfg, run, st, spec, rendered, &ctx, notes).await?;
    }

    if !changed {
        finish_if_done(tx, cfg, run, &steps, notes).await?;
    }
    Ok(changed)
}

fn short_error(e: &Option<Value>) -> String {
    e.as_ref()
        .and_then(|v| v.get("message").and_then(Value::as_str).map(str::to_owned).or_else(|| Some(v.to_string())))
        .unwrap_or_default()
        .chars()
        .take(300)
        .collect()
}

fn run_url(cfg: &EngineConfig, id: Uuid) -> String {
    format!("{}/runs/{id}", cfg.base_url.trim_end_matches('/'))
}

/// Apply worker outcomes written onto done-but-unapplied tasks.
async fn apply_outcomes(tx: &mut Transaction<'_, Postgres>, run: &RunState) -> Result<bool> {
    let rows = sqlx::query(
        "SELECT id, step_id, attempt, generation, outcome FROM tasks WHERE run_id = $1 AND status = 'done' AND NOT applied ORDER BY id FOR UPDATE",
    )
    .bind(run.id)
    .fetch_all(&mut **tx)
    .await?;
    let any = !rows.is_empty();
    for r in rows {
        let task_id: i64 = r.get("id");
        let step_id: String = r.get("step_id");
        let attempt: i32 = r.get("attempt");
        let generation: i32 = r.get("generation");
        let outcome: Value = r.get::<Option<Value>, _>("outcome").unwrap_or_else(|| json!({"ok": false}));
        sqlx::query("UPDATE tasks SET applied = true WHERE id = $1").bind(task_id).execute(&mut **tx).await?;
        // A stale task (its step was reset or cancelled since) is ignored.
        let current: Option<(String, i32, i32)> =
            sqlx::query_as("SELECT status::text, attempt, generation FROM steps WHERE run_id = $1 AND step_id = $2")
                .bind(run.id)
                .bind(&step_id)
                .fetch_optional(&mut **tx)
                .await?;
        match current {
            Some((status, a, g)) if a == attempt && g == generation && matches!(status.as_str(), "ready" | "running") => {}
            _ => continue,
        }
        if outcome.get("ok").and_then(Value::as_bool) == Some(true) {
            let output = outcome.get("output").cloned().unwrap_or(Value::Null);
            set_step(tx, run.id, &step_id, "completed", Some(output), None).await?;
            continue;
        }
        let error = outcome.get("error").cloned().unwrap_or_else(|| json!({"message": "step failed"}));
        let retryable = error.get("retryable").and_then(Value::as_bool).unwrap_or(true);
        let spec = run.spec.step(&step_id);
        let retry = spec.and_then(|s| s.retry.as_ref());
        let max_attempts = retry.map_or(1, |r| r.max_attempts) as i32;
        if retryable && attempt < max_attempts {
            let base = retry.and_then(|r| r.backoff.as_deref()).map(parse_duration).transpose()?.unwrap_or(Duration::from_secs(10));
            let cap = retry.and_then(|r| r.max_backoff.as_deref()).map(parse_duration).transpose()?.unwrap_or(Duration::from_secs(600));
            let delay = base.saturating_mul(2u32.saturating_pow((attempt - 1).max(0) as u32)).min(cap);
            let spec = spec.expect("retry implies spec");
            let input: Value = sqlx::query_scalar("SELECT input FROM tasks WHERE id = $1").bind(task_id).fetch_one(&mut **tx).await?;
            enqueue(tx, run.id, spec, attempt + 1, input, delay).await?;
            foreman_store::append_log(
                &mut **tx,
                run.id,
                Some(&step_id),
                "system",
                &[format!("attempt {attempt} failed ({}); retrying in {}", short_error(&Some(error.clone())), humantime::format_duration(delay))],
            )
            .await?;
            sqlx::query("UPDATE steps SET error = $3 WHERE run_id = $1 AND step_id = $2")
                .bind(run.id)
                .bind(&step_id)
                .bind(&error)
                .execute(&mut **tx)
                .await?;
        } else {
            set_step(tx, run.id, &step_id, "failed", None, Some(error)).await?;
        }
    }
    Ok(any)
}

pub(crate) async fn set_step(
    tx: &mut Transaction<'_, Postgres>,
    run_id: Uuid,
    step_id: &str,
    status: &str,
    output: Option<Value>,
    error: Option<Value>,
) -> Result<()> {
    let terminal = is_terminal(status);
    sqlx::query(
        "UPDATE steps SET status = $3::step_status, output = coalesce($4, output), error = $5,
             started_at = coalesce(started_at, now()),
             finished_at = CASE WHEN $6 THEN now() ELSE finished_at END,
             loop_checked = CASE WHEN $6 THEN false ELSE loop_checked END
         WHERE run_id = $1 AND step_id = $2",
    )
    .bind(run_id)
    .bind(step_id)
    .bind(status)
    .bind(output)
    .bind(error)
    .bind(terminal)
    .execute(&mut **tx)
    .await?;
    if terminal {
        foreman_store::append_log(&mut **tx, run_id, Some(step_id), "system", &[format!("step {step_id}: {status}")]).await?;
    }
    Ok(())
}

async fn mark_loop_checked(tx: &mut Transaction<'_, Postgres>, run_id: Uuid, step_id: &str) -> Result<()> {
    sqlx::query("UPDATE steps SET loop_checked = true WHERE run_id = $1 AND step_id = $2")
        .bind(run_id)
        .bind(step_id)
        .execute(&mut **tx)
        .await?;
    Ok(())
}

async fn loop_back(tx: &mut Transaction<'_, Postgres>, run: &mut RunState, from: &StepRow, to: &str) -> Result<()> {
    let reset = run.spec.descendants(to);
    crate::trigger::stop_steps(tx, run.id, Some(&reset), "loop-back reset").await?;
    let feedback = json!({
        "from": from.step_id,
        "status": from.status,
        "output": from.output,
        "error": from.error,
        "iteration": from.iteration + 1,
    });
    sqlx::query(
        "UPDATE runs SET context = jsonb_set(jsonb_set(context, '{feedback}', coalesce(context->'feedback', '{}')), ARRAY['feedback', $2], $3)
         WHERE id = $1",
    )
    .bind(run.id)
    .bind(to)
    .bind(&feedback)
    .execute(&mut **tx)
    .await?;
    if run.context.get("feedback").is_none() {
        run.context["feedback"] = json!({});
    }
    run.context["feedback"][to] = feedback;
    sqlx::query(
        "UPDATE steps SET status = 'pending', output = NULL, error = NULL, attempt = 0, started_at = NULL, finished_at = NULL,
             loop_checked = false, generation = generation + 1
         WHERE run_id = $1 AND step_id = ANY($2)",
    )
    .bind(run.id)
    .bind(&reset)
    .execute(&mut **tx)
    .await?;
    sqlx::query("UPDATE steps SET iteration = iteration + 1 WHERE run_id = $1 AND step_id = $2")
        .bind(run.id)
        .bind(&from.step_id)
        .execute(&mut **tx)
        .await?;
    foreman_store::append_log(
        &mut **tx,
        run.id,
        Some(&from.step_id),
        "system",
        &[format!("loop-back from {} to {to} (iteration {})", from.step_id, from.iteration + 1)],
    )
    .await?;
    Ok(())
}

async fn enqueue(tx: &mut Transaction<'_, Postgres>, run_id: Uuid, spec: &Step, attempt: i32, input: Value, delay: Duration) -> Result<()> {
    let timeout_ms = spec.timeout.as_deref().map(parse_duration).transpose()?.map(|d| d.as_millis() as i64);
    // SDK step kinds go to the worker that registered them.
    let tag = spec.tag.clone().unwrap_or_else(|| match spec.kind.strip_prefix("sdk:").and_then(|k| k.split_once('/')) {
        Some((worker, _)) => format!("sdk:{worker}"),
        None => "default".into(),
    });
    sqlx::query(
        "INSERT INTO tasks (run_id, step_id, attempt, tag, kind, input, timeout_ms, available_at, generation)
         VALUES ($1, $2, $3, $4, $5, $6, $7, now() + $8 * interval '1 millisecond',
                 (SELECT generation FROM steps WHERE run_id = $1 AND step_id = $2))",
    )
    .bind(run_id)
    .bind(&spec.id)
    .bind(attempt)
    .bind(tag)
    .bind(base_kind(&spec.kind))
    .bind(input)
    .bind(timeout_ms)
    .bind(delay.as_millis() as f64)
    .execute(&mut **tx)
    .await?;
    sqlx::query("UPDATE steps SET status = 'ready', attempt = $3, started_at = coalesce(started_at, now()) WHERE run_id = $1 AND step_id = $2")
        .bind(run_id)
        .bind(&spec.id)
        .bind(attempt)
        .execute(&mut **tx)
        .await?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn dispatch(
    tx: &mut Transaction<'_, Postgres>,
    cfg: &EngineConfig,
    run: &RunState,
    st: &StepRow,
    spec: &Step,
    with: Value,
    ctx: &Value,
    notes: &mut Vec<Notification>,
) -> Result<()> {
    let kind = base_kind(&spec.kind);
    let fail = |m: String| Some(json!({"message": m}));
    match kind {
        "noop" => set_step(tx, run.id, &st.step_id, "completed", Some(json!({})), None).await,
        "transform" => {
            // `value:` (already rendered) or `expr:` (CEL over the context).
            let out = match (with.get("value"), with.get("expr").and_then(Value::as_str)) {
                (_, Some(expr)) => eval_cel(expr, ctx).map_err(|e| e.to_string()),
                (Some(v), None) => Ok(v.clone()),
                (None, None) => Err("transform needs `value` or `expr`".into()),
            };
            match out {
                Ok(v) => set_step(tx, run.id, &st.step_id, "completed", Some(v), None).await,
                Err(e) => set_step(tx, run.id, &st.step_id, "failed", None, fail(e)).await,
            }
        }
        "wait.sleep" => {
            let Some(d) = with.get("duration").and_then(Value::as_str) else {
                return set_step(tx, run.id, &st.step_id, "failed", None, fail("wait.sleep needs `duration`".into())).await;
            };
            let d = parse_duration(d)?;
            crate::waits::open_waitpoint(tx, run.id, &st.step_id, "sleep", json!({}), Some(d)).await?;
            set_step(tx, run.id, &st.step_id, "waiting", None, None).await
        }
        "wait.approval" => {
            let timeout = with.get("timeout").and_then(Value::as_str).map(parse_duration).transpose()?;
            let wp = crate::waits::open_waitpoint(tx, run.id, &st.step_id, "approval", with.clone(), timeout).await?;
            set_step(tx, run.id, &st.step_id, "waiting", None, None).await?;
            let title = with.get("title").and_then(Value::as_str).map_or_else(|| format!("{}: {} needs approval", run.workflow, st.step_id), str::to_owned);
            let url = format!("{}/approvals/{wp}", cfg.base_url.trim_end_matches('/'));
            notes.push(Notification {
                title,
                message: with.get("message").and_then(Value::as_str).unwrap_or("A foreman run is waiting for your decision.").to_owned(),
                click: Some(url.clone()),
                actions: vec![("Review".into(), url)],
            });
            Ok(())
        }
        "wait.event" => {
            let Some(key) = with.get("key").and_then(Value::as_str) else {
                return set_step(tx, run.id, &st.step_id, "failed", None, fail("wait.event needs `key`".into())).await;
            };
            let timeout = with.get("timeout").and_then(Value::as_str).map(parse_duration).transpose()?;
            let spec = json!({ "key": key, "filter": with.get("filter") });
            crate::waits::lock_event_key(tx, key).await?;
            let wp = crate::waits::open_waitpoint(tx, run.id, &st.step_id, "event", spec.clone(), timeout).await?;
            set_step(tx, run.id, &st.step_id, "waiting", None, None).await?;
            // Events are cached: one emitted since the run started counts.
            crate::waits::match_cached_events(tx, wp, run.created_at, &spec).await
        }
        "event.emit" => {
            let Some(key) = with.get("key").and_then(Value::as_str) else {
                return set_step(tx, run.id, &st.step_id, "failed", None, fail("event.emit needs `key`".into())).await;
            };
            let payload = with.get("payload").cloned().unwrap_or_else(|| json!({}));
            let n = crate::waits::emit_event_tx(tx, key, payload, &format!("run:{}", run.id)).await?;
            set_step(tx, run.id, &st.step_id, "completed", Some(json!({"resolved_waits": n})), None).await
        }
        "workflow.spawn" => {
            let Some(name) = with.get("workflow").and_then(Value::as_str) else {
                return set_step(tx, run.id, &st.step_id, "failed", None, fail("workflow.spawn needs `workflow`".into())).await;
            };
            let input = with.get("input").cloned().unwrap_or_else(|| json!({}));
            let wait = with.get("wait").and_then(Value::as_bool).unwrap_or(true);
            let opts = crate::TriggerOpts {
                by: format!("run:{}", run.id),
                dedup_key: Some(format!("spawn:{}:{}:{}", run.id, st.step_id, st.iteration)),
                parent: Some((run.id, st.step_id.clone())),
                webhook: false,
            };
            let out = match crate::trigger::trigger_tx(tx, name, input, &opts).await {
                Ok(o) => o,
                Err(e) => return set_step(tx, run.id, &st.step_id, "failed", None, fail(e.to_string())).await,
            };
            match (out.run_id(), wait) {
                (Some(child), true) => {
                    crate::waits::open_waitpoint(tx, run.id, &st.step_id, "child", json!({"run_id": child}), None).await?;
                    set_step(tx, run.id, &st.step_id, "waiting", None, None).await
                }
                (child, _) => set_step(tx, run.id, &st.step_id, "completed", Some(json!({"run_id": child, "outcome": out})), None).await,
            }
        }
        "kv.get" | "kv.set" => {
            let ns = with.get("namespace").and_then(Value::as_str).unwrap_or(&run.workflow).to_owned();
            let Some(key) = with.get("key").and_then(Value::as_str) else {
                return set_step(tx, run.id, &st.step_id, "failed", None, fail(format!("{kind} needs `key`"))).await;
            };
            if kind == "kv.get" {
                let v: Option<Value> = sqlx::query_scalar("SELECT value FROM kv WHERE namespace = $1 AND key = $2")
                    .bind(&ns)
                    .bind(key)
                    .fetch_optional(&mut **tx)
                    .await?;
                let out = json!({ "found": v.is_some(), "value": v.or_else(|| with.get("default").cloned()).unwrap_or(Value::Null) });
                set_step(tx, run.id, &st.step_id, "completed", Some(out), None).await
            } else {
                let value = with.get("value").cloned().unwrap_or(Value::Null);
                sqlx::query(
                    "INSERT INTO kv (namespace, key, value) VALUES ($1, $2, $3)
                     ON CONFLICT (namespace, key) DO UPDATE SET value = EXCLUDED.value, updated_at = now()",
                )
                .bind(&ns)
                .bind(key)
                .bind(&value)
                .execute(&mut **tx)
                .await?;
                set_step(tx, run.id, &st.step_id, "completed", Some(json!({"value": value})), None).await
            }
        }
        _ => enqueue(tx, run.id, spec, st.attempt + 1, with, Duration::ZERO).await,
    }
}

async fn finish_if_done(
    tx: &mut Transaction<'_, Postgres>,
    cfg: &EngineConfig,
    run: &RunState,
    steps: &[StepRow],
    notes: &mut Vec<Notification>,
) -> Result<()> {
    let in_failure = run.context.get("failed").and_then(Value::as_bool).unwrap_or(false);
    let section = if in_failure { "on_failure" } else { "main" };
    if !steps.iter().filter(|s| s.section == section).all(|s| is_terminal(&s.status)) {
        return Ok(());
    }
    let status = if in_failure {
        "failed"
    } else if steps.iter().any(|s| s.section == "main" && s.status == "cancelled") {
        "cancelled"
    } else {
        "succeeded"
    };
    if !in_failure {
        // on_failure never ran.
        sqlx::query("UPDATE steps SET status = 'skipped' WHERE run_id = $1 AND section = 'on_failure' AND status = 'pending'")
            .bind(run.id)
            .execute(&mut **tx)
            .await?;
    }
    sqlx::query("UPDATE runs SET status = $2::run_status, finished_at = now() WHERE id = $1")
        .bind(run.id)
        .bind(status)
        .execute(&mut **tx)
        .await?;
    foreman_store::append_log(&mut **tx, run.id, None, "system", &[format!("run {status}")]).await?;
    tracing::info!(run_id = %run.id, workflow = %run.workflow, status, "run finished");
    let _ = (cfg, notes);
    after_run_finished(tx, run.id).await
}

/// Resolve a parent's child wait and wake runs queued behind this one.
pub(crate) async fn after_run_finished(tx: &mut Transaction<'_, Postgres>, run_id: Uuid) -> Result<()> {
    let row = sqlx::query("SELECT status::text AS status, workflow_id, concurrency_key, error FROM runs WHERE id = $1")
        .bind(run_id)
        .fetch_one(&mut **tx)
        .await?;
    let status: String = row.get("status");
    let error: Option<Value> = row.get("error");
    let outputs: Vec<(String, Option<Value>)> =
        sqlx::query_as("SELECT step_id, output FROM steps WHERE run_id = $1 AND section = 'main' AND status = 'completed'")
            .bind(run_id)
            .fetch_all(&mut **tx)
            .await?;
    let steps: Map<String, Value> = outputs.into_iter().map(|(k, v)| (k, v.unwrap_or(Value::Null))).collect();
    let waits: Vec<(Uuid, Uuid, String)> = sqlx::query_as(
        "SELECT id, run_id, step_id FROM waitpoints WHERE kind = 'child' AND resolved_at IS NULL AND spec->>'run_id' = $1::text",
    )
    .bind(run_id)
    .fetch_all(&mut **tx)
    .await?;
    for (wp, parent, step) in waits {
        let resolution = json!({ "run_id": run_id, "status": status, "steps": steps, "error": error });
        crate::waits::resolve_waitpoint(tx, wp, parent, &step, &resolution, "engine", status == "succeeded").await?;
    }
    // Queued runs waiting on a concurrency slot (any key: cheap and simple).
    sqlx::query(
        "UPDATE runs SET dirty = true WHERE status = 'queued' AND NOT dirty AND start_after <= now()
         AND workflow_id IN (SELECT id FROM workflows WHERE name = (SELECT w.name FROM workflows w JOIN runs r ON r.workflow_id = w.id WHERE r.id = $1))",
    )
    .bind(run_id)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

/// Used by the reaper: claimed-by-dead-worker tasks get an outcome.
pub(crate) async fn expire_leases(pool: &PgPool) -> Result<usize> {
    let expired: Vec<TaskRow> = sqlx::query_as(sqlx::AssertSqlSafe(format!(
        "UPDATE tasks SET status = 'done', outcome = $1
         WHERE status = 'leased' AND lease_expires_at < now() RETURNING {}",
        foreman_store::TASK_COLUMNS
    )))
    .bind(json!({ "ok": false, "error": { "message": "worker lease expired (worker died or hung)", "retryable": true } }))
    .fetch_all(pool)
    .await?;
    for t in &expired {
        tracing::warn!(task = t.id, run_id = %t.run_id, step = %t.step_id, "lease expired");
        foreman_store::mark_dirty(pool, t.run_id).await?;
    }
    Ok(expired.len())
}
