//! The engine loop: drain dirty runs, wake debounced/delayed runs, expire
//! leases and waits, fire cron schedules, prune old logs.

use std::time::{Duration, Instant};

use chrono::{DateTime, Utc};
use foreman_core::Workflow;
use foreman_core::schedule::next_fire;
use sqlx::PgPool;
use sqlx::postgres::PgListener;
use uuid::Uuid;

use crate::{EngineConfig, Result, TriggerOpts, advance_run};

/// Bring `schedules` in line with the latest version of every workflow:
/// new cron triggers get a row, changed patterns are rescheduled, removed
/// ones are dropped. Unchanged rows keep their next_fire_at.
pub async fn sync_schedules(pool: &PgPool) -> Result<()> {
    let mut tx = pool.begin().await?;
    let mut keep: Vec<(String, i32)> = Vec::new();
    for w in foreman_store::latest_workflows(pool).await? {
        let Ok(wf) = serde_json::from_value::<Workflow>(w.spec) else { continue };
        for (i, pattern, tz) in wf.crons() {
            let next = match next_fire(pattern, tz, Utc::now()) {
                Ok(t) => t,
                Err(e) => {
                    tracing::warn!(workflow = %w.name, error = %e, "bad cron pattern");
                    continue;
                }
            };
            sqlx::query(
                "INSERT INTO schedules (workflow, trigger_index, pattern, timezone, next_fire_at) VALUES ($1, $2, $3, $4, $5)
                 ON CONFLICT (workflow, trigger_index) DO UPDATE
                 SET pattern = EXCLUDED.pattern, timezone = EXCLUDED.timezone,
                     next_fire_at = CASE WHEN schedules.pattern IS DISTINCT FROM EXCLUDED.pattern
                                          OR schedules.timezone IS DISTINCT FROM EXCLUDED.timezone
                                         THEN EXCLUDED.next_fire_at ELSE schedules.next_fire_at END",
            )
            .bind(&w.name)
            .bind(i as i32)
            .bind(pattern)
            .bind(tz)
            .bind(next)
            .execute(&mut *tx)
            .await?;
            keep.push((w.name.clone(), i as i32));
        }
    }
    let (names, idx): (Vec<String>, Vec<i32>) = keep.into_iter().unzip();
    sqlx::query(
        "DELETE FROM schedules s WHERE NOT EXISTS (SELECT 1 FROM unnest($1::text[], $2::int[]) k(w, i) WHERE k.w = s.workflow AND k.i = s.trigger_index)",
    )
    .bind(&names)
    .bind(&idx)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(())
}

#[allow(clippy::type_complexity)]
async fn fire_crons(pool: &PgPool) -> Result<usize> {
    let mut tx = pool.begin().await?;
    let due: Vec<(String, i32, String, Option<String>, DateTime<Utc>)> = sqlx::query_as(
        "SELECT workflow, trigger_index, pattern, timezone, next_fire_at FROM schedules
         WHERE next_fire_at <= now() FOR UPDATE SKIP LOCKED",
    )
    .fetch_all(&mut *tx)
    .await?;
    let n = due.len();
    for (workflow, idx, pattern, tz, at) in due {
        let next = next_fire(&pattern, tz.as_deref(), Utc::now().max(at)).unwrap_or(at + chrono::Duration::days(1));
        sqlx::query("UPDATE schedules SET next_fire_at = $3 WHERE workflow = $1 AND trigger_index = $2")
            .bind(&workflow)
            .bind(idx)
            .bind(next)
            .execute(&mut *tx)
            .await?;
        let opts = TriggerOpts {
            by: format!("cron:{idx}"),
            dedup_key: Some(format!("cron:{idx}:{}", at.to_rfc3339())),
            ..Default::default()
        };
        match crate::trigger::trigger_tx(&mut tx, &workflow, serde_json::json!({ "scheduled_at": at }), &opts).await {
            Ok(o) => tracing::info!(%workflow, ?o, "cron fired"),
            Err(e) => tracing::warn!(%workflow, error = %e, "cron trigger failed"),
        }
    }
    tx.commit().await?;
    Ok(n)
}

/// One engine iteration. Returns how many runs it advanced.
pub async fn tick_once(pool: &PgPool, cfg: &EngineConfig, last_tick: DateTime<Utc>) -> Result<usize> {
    crate::advance::expire_leases(pool).await?;
    crate::waits::expire_waits(pool).await?;
    fire_crons(pool).await?;
    // Debounced or delayed runs whose start time arrived since the last tick.
    sqlx::query("UPDATE runs SET dirty = true WHERE status = 'queued' AND NOT dirty AND start_after <= now() AND start_after > $1")
        .bind(last_tick - chrono::Duration::seconds(1))
        .execute(pool)
        .await?;
    let mut advanced = 0;
    loop {
        let ids: Vec<Uuid> = sqlx::query_scalar("SELECT id FROM runs WHERE dirty ORDER BY created_at LIMIT 100")
            .fetch_all(pool)
            .await?;
        if ids.is_empty() {
            break;
        }
        let mut progressed = false;
        for id in ids {
            match advance_run(pool, cfg, id).await {
                Ok(true) => {
                    advanced += 1;
                    progressed = true;
                }
                Ok(false) => {}
                Err(e) => {
                    // Don't spin on a broken run: record it and move on.
                    tracing::error!(run_id = %id, error = %e, "advancing run failed");
                    let _ = sqlx::query("UPDATE runs SET dirty = false WHERE id = $1").bind(id).execute(pool).await;
                    let _ = foreman_store::append_log(pool, id, None, "system", &[format!("engine error: {e}")]).await;
                }
            }
        }
        if !progressed {
            break; // all held by another engine
        }
    }
    Ok(advanced)
}

async fn janitor(pool: &PgPool, cfg: &EngineConfig) -> Result<()> {
    let secs = cfg.log_retention.as_secs() as f64;
    sqlx::query("DELETE FROM run_log WHERE ts < now() - $1 * interval '1 second'").bind(secs).execute(pool).await?;
    sqlx::query("DELETE FROM events WHERE created_at < now() - interval '30 days'").execute(pool).await?;
    sqlx::query("DELETE FROM tasks WHERE status = 'done' AND applied AND created_at < now() - interval '7 days'")
        .execute(pool)
        .await?;
    Ok(())
}

/// Run the engine forever: wake on NOTIFY (run dirtied) or every second.
pub async fn run_engine(pool: PgPool, cfg: EngineConfig, shutdown: tokio::sync::watch::Receiver<bool>) -> Result<()> {
    // Listen before the first sync, so a workflow registered in between
    // can't slip through; the periodic re-sync below covers anything else
    // (a dropped connection loses notifications).
    let mut listener = PgListener::connect_with(&pool).await?;
    listener.listen_all(["foreman_runs", "foreman_workflows"]).await?;
    sync_schedules(&pool).await?;
    let forge = tokio::spawn(crate::forge_review::run(pool.clone(), cfg.forge_poll, shutdown.clone()));
    let mut last_sync = Instant::now();
    let mut last_tick = Utc::now() - chrono::Duration::seconds(5);
    let mut last_janitor = Instant::now() - Duration::from_secs(3600);
    let mut shutdown = shutdown;
    tracing::info!("engine running");
    loop {
        let now = Utc::now();
        if let Err(e) = tick_once(&pool, &cfg, last_tick).await {
            tracing::error!(error = %e, "engine tick failed");
        }
        last_tick = now;
        if last_sync.elapsed() > Duration::from_secs(60) {
            if let Err(e) = sync_schedules(&pool).await {
                tracing::warn!(error = %e, "schedule sync failed");
            }
            last_sync = Instant::now();
        }
        if last_janitor.elapsed() > Duration::from_secs(3600) {
            if let Err(e) = janitor(&pool, &cfg).await {
                tracing::warn!(error = %e, "janitor failed");
            }
            last_janitor = Instant::now();
        }
        tokio::select! {
            _ = shutdown.changed() => break,
            n = tokio::time::timeout(Duration::from_secs(1), listener.recv()) => {
                if let Ok(Ok(note)) = n
                    && note.channel() == "foreman_workflows"
                {
                    if let Err(e) = sync_schedules(&pool).await {
                        tracing::warn!(error = %e, "schedule sync failed");
                    }
                    last_sync = Instant::now();
                }
            }
        }
    }
    let _ = forge.await;
    tracing::info!("engine stopped");
    Ok(())
}

