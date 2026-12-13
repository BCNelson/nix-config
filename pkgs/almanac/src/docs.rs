//! Search cards: one short text per node and per event, kept in `docs`.
//!
//! A card is what both keyword and semantic search see, so it carries the
//! name, type, aliases, props and the names of directly related nodes ("Kitchen
//! fridge (appliance) ... located_in: Kitchen"). Refreshed inside the write
//! transaction; the embedding is cleared and refilled by the worker.

use anyhow::Result;
use serde_json::Value;
use sqlx::{Postgres, Row, Transaction};
use uuid::Uuid;

fn render_value(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Array(a) => a.iter().map(render_value).collect::<Vec<_>>().join(", "),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

fn render_props(props: &Value) -> String {
    props
        .as_object()
        .map(|m| {
            m.iter()
                .filter(|(_, v)| !v.is_null())
                .map(|(k, v)| format!("{}: {}", k.replace('_', " "), render_value(v)))
                .collect::<Vec<_>>()
                .join("; ")
        })
        .unwrap_or_default()
}

async fn upsert(tx: &mut Transaction<'_, Postgres>, kind: &str, id: Uuid, node_id: Uuid, text: &str) -> Result<()> {
    sqlx::query(
        "INSERT INTO docs (owner_kind, owner_id, node_id, text) VALUES ($1, $2, $3, $4)
         ON CONFLICT (owner_kind, owner_id) DO UPDATE
            SET text = EXCLUDED.text, node_id = EXCLUDED.node_id, embedding = NULL, model = NULL, attempts = 0, updated_at = now()
          WHERE docs.text IS DISTINCT FROM EXCLUDED.text",
    )
    .bind(kind)
    .bind(id)
    .bind(node_id)
    .bind(text)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

pub async fn refresh_node(tx: &mut Transaction<'_, Postgres>, id: Uuid) -> Result<()> {
    let Some(n) = sqlx::query("SELECT name, type, labels, aliases, props, deleted_at IS NOT NULL AS deleted FROM nodes WHERE id = $1")
        .bind(id)
        .fetch_optional(&mut **tx)
        .await?
    else {
        return Ok(());
    };
    if n.get::<bool, _>("deleted") {
        sqlx::query("DELETE FROM docs WHERE node_id = $1").bind(id).execute(&mut **tx).await?;
        return Ok(());
    }
    let edges = sqlx::query(
        "SELECT e.type, 'out' AS dir, o.name, e.valid_to FROM edges e JOIN nodes o ON o.id = e.dst
          WHERE e.src = $1 AND e.deleted_at IS NULL AND o.deleted_at IS NULL
         UNION ALL
         SELECT e.type, 'in', o.name, e.valid_to FROM edges e JOIN nodes o ON o.id = e.src
          WHERE e.dst = $1 AND e.deleted_at IS NULL AND o.deleted_at IS NULL
         ORDER BY 1, 3 LIMIT 40",
    )
    .bind(id)
    .fetch_all(&mut **tx)
    .await?;
    let name: String = n.get("name");
    let ty: String = n.get("type");
    let mut text = format!("{name} ({})", ty.replace('_', " "));
    let aliases: Vec<String> = n.get("aliases");
    if !aliases.is_empty() {
        text.push_str(&format!(". Also called {}", aliases.join(", ")));
    }
    let props = render_props(&n.get::<Value, _>("props"));
    if !props.is_empty() {
        text.push_str(&format!(". {props}"));
    }
    let rel: Vec<String> = edges
        .iter()
        .map(|e| {
            let t = e.get::<String, _>("type").replace('_', " ");
            let o: String = e.get("name");
            let ended = if e.get::<Option<chrono::NaiveDate>, _>("valid_to").is_some() { " (former)" } else { "" };
            if e.get::<String, _>("dir") == "out" { format!("{t}: {o}{ended}") } else { format!("{o} {t} this{ended}") }
        })
        .collect();
    if !rel.is_empty() {
        text.push_str(&format!(". {}", rel.join("; ")));
    }
    upsert(tx, "node", id, id, &text).await
}

pub async fn refresh_event(tx: &mut Transaction<'_, Postgres>, id: Uuid) -> Result<()> {
    let Some(e) = sqlx::query(
        "SELECT ev.node_id, ev.kind, ev.at, ev.props, ev.note, ev.deleted_at IS NOT NULL AS deleted, n.name, n.type,
                COALESCE((SELECT string_agg(r.role || ': ' || rn.name, '; ') FROM event_refs r JOIN nodes rn ON rn.id = r.node_id WHERE r.event_id = ev.id), '') AS refs
           FROM events ev JOIN nodes n ON n.id = ev.node_id WHERE ev.id = $1",
    )
    .bind(id)
    .fetch_optional(&mut **tx)
    .await?
    else {
        return Ok(());
    };
    if e.get::<bool, _>("deleted") {
        sqlx::query("DELETE FROM docs WHERE owner_kind = 'event' AND owner_id = $1").bind(id).execute(&mut **tx).await?;
        return Ok(());
    }
    let at: chrono::DateTime<chrono::Utc> = e.get("at");
    let mut text = format!(
        "{} {} on {} ({})",
        at.format("%Y-%m-%d"),
        e.get::<String, _>("kind").replace('_', " "),
        e.get::<String, _>("name"),
        e.get::<String, _>("type").replace('_', " ")
    );
    let props = render_props(&e.get::<Value, _>("props"));
    if !props.is_empty() {
        text.push_str(&format!(". {props}"));
    }
    let refs: String = e.get("refs");
    if !refs.is_empty() {
        text.push_str(&format!(". {refs}"));
    }
    let note: String = e.get("note");
    if !note.is_empty() {
        text.push_str(&format!(". {note}"));
    }
    upsert(tx, "event", id, e.get("node_id"), &text).await
}
