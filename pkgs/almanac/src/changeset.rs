//! The write path. Every change, from any caller, is a list of operations
//! applied in one transaction: validated against the catalog, recorded in
//! `revisions`, and reflected in the search cards. A dry run is the same code
//! rolled back, so a preview is exactly what a commit would do.

use std::collections::{HashMap, HashSet};

use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sqlx::{PgPool, Postgres, Row, Transaction};
use uuid::Uuid;

use crate::catalog::{self, Catalog, RefSet};
use crate::docs;

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Op {
    /// Create a node (no id) or update one (id). Props merge; a null prop is removed.
    UpsertNode {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        id: Option<String>,
        /// Label for a new node; later ops in the same changeset can use "tmp:<label>".
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tmp: Option<String>,
        #[serde(default, rename = "type", skip_serializing_if = "Option::is_none")]
        type_: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        aliases: Option<Vec<String>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        props: Option<Map<String, Value>>,
        /// Extra traits beyond the type's (replaces the node's extra traits).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        traits: Option<Vec<String>>,
        /// When the change happened (YYYY-MM-DD, default today); dates the
        /// edges of history-keeping ref fields.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        as_of: Option<String>,
    },
    DeleteNode { id: String },
    Relate {
        src: String,
        #[serde(rename = "type")]
        type_: String,
        dst: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        props: Option<Map<String, Value>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        valid_from: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        valid_to: Option<String>,
    },
    /// The relation stopped holding (moved out, sold): sets valid_to (default today).
    EndRelation {
        edge_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        valid_to: Option<String>,
    },
    /// Remove an edge recorded by mistake.
    DeleteEdge { edge_id: String },
    LogEvent {
        node: String,
        kind: String,
        /// ISO date or timestamp; default now.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        at: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        props: Option<Map<String, Value>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        note: Option<String>,
        /// role -> node id, or a list of ids.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        refs: Option<Map<String, Value>>,
    },
    DeleteEvent { id: String },
}

#[derive(Debug, Default, Serialize)]
pub struct Outcome {
    pub ok: bool,
    pub committed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changeset_id: Option<Uuid>,
    /// tmp label -> id of the created node.
    pub created: Map<String, Value>,
    pub changes: Vec<String>,
    pub errors: Vec<String>,
    pub warnings: Vec<String>,
}

pub struct Meta<'a> {
    pub actor: &'a str,
    pub reason: &'a str,
    pub run_id: Option<Uuid>,
}

struct Ctx<'c> {
    cat: &'c Catalog,
    changeset: Uuid,
    actor: String,
    reason: String,
    run_id: Option<Uuid>,
    tmp: HashMap<String, Uuid>,
    nodes: HashSet<Uuid>,
    renamed: HashSet<Uuid>,
    events: HashSet<Uuid>,
    out: Outcome,
}

/// Errors from validation (the op is skipped, the changeset fails) versus
/// database errors (the transaction is dead, stop).
enum OpErr {
    Invalid(String),
    Db(anyhow::Error),
}
impl From<sqlx::Error> for OpErr {
    fn from(e: sqlx::Error) -> Self {
        OpErr::Db(e.into())
    }
}
impl From<anyhow::Error> for OpErr {
    fn from(e: anyhow::Error) -> Self {
        OpErr::Db(e)
    }
}
fn invalid<T>(s: impl Into<String>) -> Result<T, OpErr> {
    Err(OpErr::Invalid(s.into()))
}

pub async fn apply(pool: &PgPool, cat: &Catalog, ops: &[Op], meta: Meta<'_>, dry_run: bool) -> Result<Outcome> {
    let mut tx = pool.begin().await?;
    let mut ctx = Ctx {
        cat,
        changeset: Uuid::now_v7(),
        actor: meta.actor.to_owned(),
        reason: meta.reason.to_owned(),
        run_id: meta.run_id,
        tmp: HashMap::new(),
        nodes: HashSet::new(),
        renamed: HashSet::new(),
        events: HashSet::new(),
        out: Outcome::default(),
    };
    if ops.is_empty() {
        ctx.out.errors.push("the changeset is empty".into());
    }
    for (i, op) in ops.iter().enumerate() {
        match apply_op(&mut tx, &mut ctx, op).await {
            Ok(()) => {}
            Err(OpErr::Invalid(e)) => ctx.out.errors.push(format!("op {i} ({}): {e}", op_name(op))),
            Err(OpErr::Db(e)) => {
                ctx.out.errors.push(format!("op {i} ({}): database error: {e:#}", op_name(op)));
                break;
            }
        }
    }
    if ctx.out.errors.is_empty() {
        // Cards of renamed nodes appear in their events' cards too.
        let renamed: Vec<Uuid> = ctx.renamed.iter().copied().collect();
        if !renamed.is_empty() {
            let rows = sqlx::query("SELECT id FROM events WHERE node_id = ANY($1) AND deleted_at IS NULL LIMIT 1000").bind(&renamed).fetch_all(&mut *tx).await?;
            ctx.events.extend(rows.iter().map(|r| r.get::<Uuid, _>("id")));
            // Document chunks carry the title too: re-extract renamed documents.
            sqlx::query("DELETE FROM doc_text WHERE node_id = ANY($1)").bind(&renamed).execute(&mut *tx).await?;
        }
        for id in &ctx.nodes {
            docs::refresh_node(&mut tx, *id).await?;
        }
        for id in &ctx.events {
            docs::refresh_event(&mut tx, *id).await?;
        }
    }
    let mut out = ctx.out;
    out.ok = out.errors.is_empty();
    if out.ok && !dry_run {
        sqlx::query("SELECT pg_notify('almanac_embed', ''), pg_notify('almanac_docs', '')").execute(&mut *tx).await?;
        tx.commit().await?;
        out.committed = true;
        out.changeset_id = Some(ctx.changeset);
    } else {
        tx.rollback().await?;
        if dry_run {
            // Ids of nodes a dry run would create are not real yet.
            for v in out.created.values_mut() {
                *v = json!("(assigned on commit)");
            }
        }
    }
    Ok(out)
}

fn op_name(op: &Op) -> &'static str {
    match op {
        Op::UpsertNode { id: Some(_), .. } => "update_node",
        Op::UpsertNode { .. } => "create_node",
        Op::DeleteNode { .. } => "delete_node",
        Op::Relate { .. } => "relate",
        Op::EndRelation { .. } => "end_relation",
        Op::DeleteEdge { .. } => "delete_edge",
        Op::LogEvent { .. } => "log_event",
        Op::DeleteEvent { .. } => "delete_event",
    }
}

struct NodeRow {
    id: Uuid,
    type_: String,
    name: String,
    labels: Vec<String>,
    extra: Vec<String>,
    aliases: Vec<String>,
    props: Map<String, Value>,
}

async fn load_node(tx: &mut Transaction<'_, Postgres>, id: Uuid, lock: bool) -> Result<Option<NodeRow>, OpErr> {
    let sql = format!(
        "SELECT id, type, name, labels, extra_traits, aliases, props FROM nodes WHERE id = $1 AND deleted_at IS NULL{}",
        if lock { " FOR UPDATE" } else { "" }
    );
    let r = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(id).fetch_optional(&mut **tx).await?;
    Ok(r.map(|r| NodeRow {
        id: r.get("id"),
        type_: r.get("type"),
        name: r.get("name"),
        labels: r.get("labels"),
        extra: r.get("extra_traits"),
        aliases: r.get("aliases"),
        props: r.get::<Value, _>("props").as_object().cloned().unwrap_or_default(),
    }))
}

/// "tmp:<label>", a UUID, or an exact name/alias matching one live node.
async fn lookup(tx: &mut Transaction<'_, Postgres>, ctx: &Ctx<'_>, s: &str) -> Result<NodeRow, OpErr> {
    let id = if let Some(label) = s.strip_prefix("tmp:") {
        *ctx.tmp.get(label).ok_or_else(|| OpErr::Invalid(format!("`{s}`: no earlier op in this changeset created a node with tmp `{label}`")))?
    } else if let Ok(id) = s.parse::<Uuid>() {
        id
    } else {
        let rows = sqlx::query("SELECT id FROM nodes WHERE deleted_at IS NULL AND (lower(name) = lower($1) OR lower($1) = ANY (SELECT lower(a) FROM unnest(aliases) a)) LIMIT 3")
            .bind(s)
            .fetch_all(&mut **tx)
            .await?;
        match rows.len() {
            1 => rows[0].get("id"),
            0 => return invalid(format!("no node named `{s}` (use an id, or resolve first)")),
            n => return invalid(format!("`{s}` names {n} nodes; use an id")),
        }
    };
    load_node(tx, id, false).await?.ok_or_else(|| OpErr::Invalid(format!("node {id} does not exist (or was deleted)")))
}

async fn revision(tx: &mut Transaction<'_, Postgres>, ctx: &Ctx<'_>, kind: &str, id: Uuid, op: &str, before: Option<Value>, after: Option<Value>) -> Result<(), OpErr> {
    sqlx::query("INSERT INTO revisions (entity_kind, entity_id, op, before, after, actor, changeset_id, run_id, reason) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)")
        .bind(kind)
        .bind(id.to_string())
        .bind(op)
        .bind(before)
        .bind(after)
        .bind(&ctx.actor)
        .bind(ctx.changeset)
        .bind(ctx.run_id)
        .bind(&ctx.reason)
        .execute(&mut **tx)
        .await?;
    Ok(())
}

fn node_snapshot(type_: &str, name: &str, extra: &[String], aliases: &[String], props: &Map<String, Value>) -> Value {
    json!({"type": type_, "name": name, "extra_traits": extra, "aliases": aliases, "props": props})
}

fn as_of_date(s: Option<&str>) -> Result<Option<chrono::NaiveDate>, OpErr> {
    s.map(|s| parse_date("as_of", s)).transpose()
}

fn parse_date(field: &str, s: &str) -> Result<chrono::NaiveDate, OpErr> {
    chrono::NaiveDate::parse_from_str(s.get(..10).unwrap_or(s), "%Y-%m-%d").map_err(|_| OpErr::Invalid(format!("{field}: expected YYYY-MM-DD")))
}

fn short(v: &Value) -> String {
    let s = match v {
        Value::String(s) => format!("{s:?}"),
        other => other.to_string(),
    };
    if s.len() > 60 { format!("{}…", &s[..s.floor_char_boundary(57)]) } else { s }
}

async fn apply_op(tx: &mut Transaction<'_, Postgres>, ctx: &mut Ctx<'_>, op: &Op) -> Result<(), OpErr> {
    match op {
        Op::UpsertNode { id: None, tmp, type_, name, aliases, props, traits, as_of } => {
            let as_of = as_of_date(as_of.as_deref())?;
            let Some(type_) = type_ else { return invalid("a new node needs a type") };
            let name = name.as_deref().map(str::trim).unwrap_or_default();
            if name.is_empty() {
                return invalid("a new node needs a name");
            }
            let extra = traits.clone().unwrap_or_default();
            let composed = ctx.cat.compose(type_, &extra).map_err(|e| OpErr::Invalid(e.join("; ")))?;
            let checked = catalog::check_props(&composed, props.as_ref().unwrap_or(&Map::new()));
            if !checked.errors.is_empty() {
                return invalid(checked.errors.join("; "));
            }
            // The commonest way a graph rots is duplicates; refuse the obvious one.
            if let Some(dup) = sqlx::query("SELECT id FROM nodes WHERE deleted_at IS NULL AND type = $1 AND lower(name) = lower($2) LIMIT 1")
                .bind(type_)
                .bind(name)
                .fetch_optional(&mut **tx)
                .await?
            {
                let dup: Uuid = dup.get("id");
                return invalid(format!("{type_} {name:?} already exists ({dup}); update it by id, or give the new one a distinguishing name"));
            }
            let mut stored = checked.props;
            stored.retain(|_, v| !v.is_null());
            check_unique(tx, &composed, type_, None, &stored).await?;
            let aliases = aliases.clone().unwrap_or_default();
            let id = Uuid::now_v7();
            sqlx::query("INSERT INTO nodes (id, type, extra_traits, labels, name, aliases, props) VALUES ($1,$2,$3,$4,$5,$6,$7)")
                .bind(id)
                .bind(type_)
                .bind(&extra)
                .bind(&composed.labels)
                .bind(name)
                .bind(&aliases)
                .bind(Value::Object(stored.clone()))
                .execute(&mut **tx)
                .await?;
            revision(tx, ctx, "node", id, "create", None, Some(node_snapshot(type_, name, &extra, &aliases, &stored))).await?;
            ctx.nodes.insert(id);
            if let Some(t) = tmp {
                if ctx.tmp.insert(t.clone(), id).is_some() {
                    return invalid(format!("tmp `{t}` is used twice"));
                }
                ctx.out.created.insert(t.clone(), json!(id));
            }
            ctx.out.warnings.extend(checked.warnings);
            ctx.out.changes.push(format!("create {type_} {name:?}{}", tmp.as_ref().map(|t| format!(" (tmp:{t})")).unwrap_or_default()));
            for (field, k, v) in stored.iter().map(|(k, v)| (k, k, v)) {
                let _ = field;
                ctx.out.changes.push(format!("  {k} = {}", short(v)));
            }
            set_refs(tx, ctx, id, &checked.refs, as_of).await?;
            Ok(())
        }
        Op::UpsertNode { id: Some(idref), tmp: _, type_, name, aliases, props, traits, as_of } => {
            let as_of = as_of_date(as_of.as_deref())?;
            let target = lookup(tx, ctx, idref).await?;
            let existing = load_node(tx, target.id, true).await?.ok_or_else(|| OpErr::Invalid("node vanished".into()))?;
            let new_type = type_.clone().unwrap_or_else(|| existing.type_.clone());
            let extra = traits.clone().unwrap_or_else(|| existing.extra.clone());
            let composed = ctx.cat.compose(&new_type, &extra).map_err(|e| OpErr::Invalid(e.join("; ")))?;
            let checked = catalog::check_props(&composed, props.as_ref().unwrap_or(&Map::new()));
            if !checked.errors.is_empty() {
                return invalid(checked.errors.join("; "));
            }
            let mut merged = existing.props.clone();
            let mut diffs = Vec::new();
            for (k, v) in &checked.props {
                let old = merged.get(k).cloned();
                if v.is_null() {
                    if let Some(o) = merged.remove(k) {
                        diffs.push(format!("  {k}: {} → (removed)", short(&o)));
                    }
                } else if old.as_ref() != Some(v) {
                    diffs.push(format!("  {k}: {} → {}", old.as_ref().map(short).unwrap_or_else(|| "(unset)".into()), short(v)));
                    merged.insert(k.clone(), v.clone());
                }
            }
            let new_name = name.as_deref().map(str::trim).filter(|s| !s.is_empty()).unwrap_or(&existing.name).to_owned();
            if new_name != existing.name {
                diffs.push(format!("  name: {:?} → {new_name:?}", existing.name));
                ctx.renamed.insert(existing.id);
            }
            let new_aliases = aliases.clone().unwrap_or_else(|| existing.aliases.clone());
            if new_aliases != existing.aliases {
                diffs.push(format!("  aliases: {:?} → {new_aliases:?}", existing.aliases));
            }
            if new_type != existing.type_ {
                diffs.push(format!("  type: {} → {new_type}", existing.type_));
                for k in merged.keys() {
                    if !composed.fields.contains_key(k) {
                        ctx.out.warnings.push(format!("`{k}` is not a field of {new_type} (kept)"));
                    }
                }
            }
            if extra != existing.extra {
                diffs.push(format!("  extra traits: {:?} → {extra:?}", existing.extra));
            }
            check_unique(tx, &composed, &new_type, Some(existing.id), &merged).await?;
            ctx.out.warnings.extend(checked.warnings);
            if diffs.is_empty() && checked.refs.is_empty() {
                ctx.out.warnings.push(format!("update of {:?} changes nothing", existing.name));
                return Ok(());
            }
            if !diffs.is_empty() {
                sqlx::query("UPDATE nodes SET type = $2, extra_traits = $3, labels = $4, name = $5, aliases = $6, props = $7, updated_at = now() WHERE id = $1")
                    .bind(existing.id)
                    .bind(&new_type)
                    .bind(&extra)
                    .bind(&composed.labels)
                    .bind(&new_name)
                    .bind(&new_aliases)
                    .bind(Value::Object(merged.clone()))
                    .execute(&mut **tx)
                    .await?;
                revision(
                    tx,
                    ctx,
                    "node",
                    existing.id,
                    "update",
                    Some(node_snapshot(&existing.type_, &existing.name, &existing.extra, &existing.aliases, &existing.props)),
                    Some(node_snapshot(&new_type, &new_name, &extra, &new_aliases, &merged)),
                )
                .await?;
                ctx.out.changes.push(format!("update {} {:?}", existing.type_, existing.name));
                ctx.out.changes.extend(diffs);
            }
            ctx.nodes.insert(existing.id);
            set_refs(tx, ctx, existing.id, &checked.refs, as_of).await?;
            Ok(())
        }
        Op::DeleteNode { id } => {
            let n = lookup(tx, ctx, id).await?;
            sqlx::query("UPDATE nodes SET deleted_at = now() WHERE id = $1").bind(n.id).execute(&mut **tx).await?;
            let edges = sqlx::query("UPDATE edges SET deleted_at = now() WHERE (src = $1 OR dst = $1) AND deleted_at IS NULL RETURNING id, src, dst")
                .bind(n.id)
                .fetch_all(&mut **tx)
                .await?;
            for e in &edges {
                revision(tx, ctx, "edge", e.get("id"), "delete", None, None).await?;
                ctx.nodes.insert(e.get("src"));
                ctx.nodes.insert(e.get("dst"));
            }
            let evs = sqlx::query("UPDATE events SET deleted_at = now() WHERE node_id = $1 AND deleted_at IS NULL RETURNING id").bind(n.id).fetch_all(&mut **tx).await?;
            for e in &evs {
                let eid: Uuid = e.get("id");
                revision(tx, ctx, "event", eid, "delete", None, None).await?;
                ctx.events.insert(eid);
            }
            revision(tx, ctx, "node", n.id, "delete", Some(node_snapshot(&n.type_, &n.name, &n.extra, &n.aliases, &n.props)), None).await?;
            ctx.nodes.insert(n.id);
            ctx.out.changes.push(format!("delete {} {:?} (and {} edges, {} events)", n.type_, n.name, edges.len(), evs.len()));
            Ok(())
        }
        Op::Relate { src, type_, dst, props, valid_from, valid_to } => {
            let s = lookup(tx, ctx, src).await?;
            let d = lookup(tx, ctx, dst).await?;
            relate(tx, ctx, &s, type_, &d, props.clone().unwrap_or_default(), valid_from.as_deref(), valid_to.as_deref()).await
        }
        Op::EndRelation { edge_id, valid_to } => {
            let id: Uuid = edge_id.parse().map_err(|_| OpErr::Invalid("edge_id is not a UUID".into()))?;
            let to = match valid_to {
                Some(s) => parse_date("valid_to", s)?,
                None => chrono::Utc::now().date_naive(),
            };
            let r = sqlx::query("UPDATE edges SET valid_to = $2 WHERE id = $1 AND deleted_at IS NULL RETURNING src, dst, type, valid_from").bind(id).bind(to).fetch_optional(&mut **tx).await?;
            let Some(r) = r else { return invalid(format!("edge {id} does not exist")) };
            if let Some(from) = r.get::<Option<chrono::NaiveDate>, _>("valid_from")
                && from > to
            {
                return invalid(format!("valid_to {to} is before valid_from {from}"));
            }
            revision(tx, ctx, "edge", id, "end", None, Some(json!({"valid_to": to}))).await?;
            ctx.nodes.insert(r.get("src"));
            ctx.nodes.insert(r.get("dst"));
            ctx.out.changes.push(format!("end {} edge {id} on {to}", r.get::<String, _>("type")));
            Ok(())
        }
        Op::DeleteEdge { edge_id } => {
            let id: Uuid = edge_id.parse().map_err(|_| OpErr::Invalid("edge_id is not a UUID".into()))?;
            let r = sqlx::query("UPDATE edges SET deleted_at = now() WHERE id = $1 AND deleted_at IS NULL RETURNING src, type, dst, props").bind(id).fetch_optional(&mut **tx).await?;
            let Some(r) = r else { return invalid(format!("edge {id} does not exist")) };
            let before = json!({"src": r.get::<Uuid, _>("src"), "type": r.get::<String, _>("type"), "dst": r.get::<Uuid, _>("dst"), "props": r.get::<Value, _>("props")});
            revision(tx, ctx, "edge", id, "delete", Some(before), None).await?;
            ctx.nodes.insert(r.get("src"));
            ctx.nodes.insert(r.get("dst"));
            ctx.out.changes.push(format!("delete {} edge {id}", r.get::<String, _>("type")));
            Ok(())
        }
        Op::LogEvent { node, kind, at, props, note, refs } => {
            let n = lookup(tx, ctx, node).await?;
            if !catalog::valid_name(kind) {
                return invalid(format!("event kind `{kind}`: lowercase snake_case"));
            }
            let composed = ctx.cat.compose(&n.type_, &n.extra).map_err(|e| OpErr::Invalid(e.join("; ")))?;
            let (eprops, errors, warnings) = catalog::check_event(&composed, kind, props.as_ref().unwrap_or(&Map::new()));
            if !errors.is_empty() {
                return invalid(errors.join("; "));
            }
            ctx.out.warnings.extend(warnings);
            let at = match at {
                Some(s) => catalog::parse_when(s).ok_or_else(|| OpErr::Invalid("at: expected an ISO date or timestamp".into()))?,
                None => chrono::Utc::now(),
            };
            let spec = composed.events.get(kind).map(|(s, _)| s.clone());
            let id = Uuid::now_v7();
            sqlx::query("INSERT INTO events (id, node_id, kind, at, props, note) VALUES ($1,$2,$3,$4,$5,$6)")
                .bind(id)
                .bind(n.id)
                .bind(kind)
                .bind(at)
                .bind(Value::Object(eprops.clone()))
                .bind(note.clone().unwrap_or_default())
                .execute(&mut **tx)
                .await?;
            let mut ref_names = Vec::new();
            for (role, v) in refs.iter().flatten() {
                let ids: Vec<String> = match v {
                    Value::String(s) => vec![s.clone()],
                    Value::Array(a) => a.iter().filter_map(|x| x.as_str().map(str::to_owned)).collect(),
                    _ => return invalid(format!("refs.{role}: a node id or a list of ids")),
                };
                for r in ids {
                    let rn = lookup(tx, ctx, &r).await?;
                    if let Some(target) = spec.as_ref().and_then(|s| s.refs.get(role))
                        && !Catalog::satisfies(&rn.type_, &rn.labels, Some(target))
                    {
                        ctx.out.warnings.push(format!("refs.{role}: {:?} is a {}, expected {target}", rn.name, rn.type_));
                    }
                    sqlx::query("INSERT INTO event_refs (event_id, role, node_id) VALUES ($1,$2,$3) ON CONFLICT DO NOTHING").bind(id).bind(role).bind(rn.id).execute(&mut **tx).await?;
                    ref_names.push(format!("{role}: {}", rn.name));
                }
            }
            revision(tx, ctx, "event", id, "create", None, Some(json!({"node": n.id, "kind": kind, "at": at, "props": eprops, "note": note, "refs": refs}))).await?;
            ctx.events.insert(id);
            ctx.out.changes.push(format!(
                "log {kind} on {:?} at {}{}",
                n.name,
                at.format("%Y-%m-%d"),
                if ref_names.is_empty() { String::new() } else { format!(" ({})", ref_names.join(", ")) }
            ));
            for (k, v) in &eprops {
                ctx.out.changes.push(format!("  {k} = {}", short(v)));
            }
            Ok(())
        }
        Op::DeleteEvent { id } => {
            let id: Uuid = id.parse().map_err(|_| OpErr::Invalid("id is not a UUID".into()))?;
            let r = sqlx::query("UPDATE events SET deleted_at = now() WHERE id = $1 AND deleted_at IS NULL RETURNING kind, node_id, at, props, note").bind(id).fetch_optional(&mut **tx).await?;
            let Some(r) = r else { return invalid(format!("event {id} does not exist")) };
            let before = json!({"node": r.get::<Uuid, _>("node_id"), "kind": r.get::<String, _>("kind"), "at": r.get::<chrono::DateTime<chrono::Utc>, _>("at"), "props": r.get::<Value, _>("props"), "note": r.get::<String, _>("note")});
            revision(tx, ctx, "event", id, "delete", Some(before), None).await?;
            ctx.events.insert(id);
            ctx.out.changes.push(format!("delete {} event {id}", r.get::<String, _>("kind")));
            Ok(())
        }
    }
}

/// Ref fields: point the node's edges of that type at the given targets.
///
/// Plain ref fields replace: edges to dropped targets are deleted. Ref fields
/// with `history` end them instead (valid_to = as_of) and date new ones
/// (valid_from = as_of), so "what was installed in romeo last year" stays
/// answerable. Edge props given with a target are validated and updated.
///
/// `as_of` is when the change happened. Ending an old link without one uses
/// today (the change is happening now); a new link without one has an
/// unknown start, which is right for recording something that has long been
/// so ("the GPU in romeo"), rather than claiming it started today.
async fn set_refs(tx: &mut Transaction<'_, Postgres>, ctx: &mut Ctx<'_>, id: Uuid, refs: &[RefSet], as_of: Option<chrono::NaiveDate>) -> Result<(), OpErr> {
    let end_on = as_of.unwrap_or_else(|| chrono::Utc::now().date_naive());
    if refs.is_empty() {
        return Ok(());
    }
    let src = load_node(tx, id, false).await?.ok_or_else(|| OpErr::Invalid("node vanished".into()))?;
    for r in refs {
        let (field, info) = (&r.field, &r.info);
        let mut targets = Vec::new();
        for (s, props) in &r.targets {
            let d = lookup(tx, ctx, s).await?;
            if !Catalog::satisfies(&d.type_, &d.labels, info.target.as_deref()) {
                return invalid(format!("`{field}`: {:?} is a {}, but {field} expects {}", d.name, d.type_, info.target.as_deref().unwrap_or("any")));
            }
            targets.push((d, props.clone()));
        }
        let old = sqlx::query("SELECT e.id, e.dst, e.props, e.valid_from, n.name FROM edges e JOIN nodes n ON n.id = e.dst WHERE e.src = $1 AND e.type = $2 AND e.deleted_at IS NULL AND e.valid_to IS NULL")
            .bind(id)
            .bind(&info.edge)
            .fetch_all(&mut **tx)
            .await?;
        let new_dsts: HashSet<Uuid> = targets.iter().map(|(t, _)| t.id).collect();
        for o in &old {
            let dst: Uuid = o.get("dst");
            if new_dsts.contains(&dst) {
                continue;
            }
            let eid: Uuid = o.get("id");
            let oname: String = o.get("name");
            if info.history {
                if let Some(from) = o.get::<Option<chrono::NaiveDate>, _>("valid_from")
                    && from > end_on
                {
                    return invalid(format!("`{field}`: {oname:?} was set on {from}, after {end_on}"));
                }
                sqlx::query("UPDATE edges SET valid_to = $2 WHERE id = $1").bind(eid).bind(end_on).execute(&mut **tx).await?;
                revision(tx, ctx, "edge", eid, "end", None, Some(json!({"valid_to": end_on, "via": field}))).await?;
                ctx.out.changes.push(format!("  {field}: no longer {oname:?} (from {end_on})"));
            } else {
                sqlx::query("UPDATE edges SET deleted_at = now() WHERE id = $1").bind(eid).execute(&mut **tx).await?;
                revision(tx, ctx, "edge", eid, "delete", Some(json!({"src": id, "type": info.edge, "dst": dst, "via": field})), None).await?;
                ctx.out.changes.push(format!("  {field}: no longer {oname:?}"));
            }
            ctx.nodes.insert(dst);
        }
        for (t, props) in &targets {
            match old.iter().find(|o| o.get::<Uuid, _>("dst") == t.id) {
                // Still linked: only the edge props may change.
                Some(o) => {
                    let mut cur = o.get::<Value, _>("props").as_object().cloned().unwrap_or_default();
                    let before = cur.clone();
                    for (k, v) in props {
                        if v.is_null() {
                            cur.remove(k);
                        } else {
                            cur.insert(k.clone(), v.clone());
                        }
                    }
                    if cur != before {
                        let eid: Uuid = o.get("id");
                        sqlx::query("UPDATE edges SET props = $2 WHERE id = $1").bind(eid).bind(Value::Object(cur.clone())).execute(&mut **tx).await?;
                        revision(tx, ctx, "edge", eid, "update", Some(json!({"props": before})), Some(json!({"props": cur}))).await?;
                        ctx.out.changes.push(format!("  {field} {:?}: {}", t.name, Value::Object(cur)));
                        ctx.nodes.insert(src.id);
                    }
                }
                None => {
                    // A replacement starts when the old link ended; a first
                    // link starts at as_of, or at an unknown date.
                    let replaced = info.history && !old.is_empty();
                    let from = if !info.history { None } else { as_of.or(replaced.then_some(end_on)).map(|d| d.to_string()) };
                    relate(tx, ctx, &src, &info.edge, t, props.clone(), from.as_deref(), None).await?;
                }
            }
        }
    }
    Ok(())
}

/// Identity keys: a `unique` field's value may appear on one live node of the type.
async fn check_unique(tx: &mut Transaction<'_, Postgres>, composed: &crate::catalog::Composed, type_: &str, id: Option<Uuid>, props: &Map<String, Value>) -> Result<(), OpErr> {
    for (f, (spec, _)) in &composed.fields {
        if !spec.unique {
            continue;
        }
        let Some(v) = props.get(f).filter(|v| !v.is_null()) else { continue };
        let text = match v {
            Value::String(s) => s.trim().to_owned(),
            other => other.to_string(),
        };
        if let Some(r) = sqlx::query("SELECT id, name FROM nodes WHERE type = $1 AND deleted_at IS NULL AND ($2::uuid IS NULL OR id <> $2) AND lower(trim(props->>$3)) = lower($4) LIMIT 1")
            .bind(type_)
            .bind(id)
            .bind(f)
            .bind(&text)
            .fetch_optional(&mut **tx)
            .await?
        {
            return invalid(format!("{type_} {:?} ({}) already has {f} {text:?}: it is the same thing, so update that node", r.get::<String, _>("name"), r.get::<Uuid, _>("id")));
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn relate(
    tx: &mut Transaction<'_, Postgres>,
    ctx: &mut Ctx<'_>,
    s: &NodeRow,
    type_: &str,
    d: &NodeRow,
    props: Map<String, Value>,
    valid_from: Option<&str>,
    valid_to: Option<&str>,
) -> Result<(), OpErr> {
    if !catalog::valid_name(type_) {
        return invalid(format!("edge type `{type_}`: lowercase snake_case"));
    }
    if s.id == d.id {
        return invalid("a node cannot relate to itself");
    }
    let vf = valid_from.map(|v| parse_date("valid_from", v)).transpose()?;
    let vt = valid_to.map(|v| parse_date("valid_to", v)).transpose()?;
    if let (Some(a), Some(b)) = (vf, vt)
        && a > b
    {
        return invalid("valid_from is after valid_to");
    }
    // Is the edge declared, by an edge spec or a ref field of the source?
    // Declared edges also type their props.
    let mut props = props;
    if let Ok(c) = ctx.cat.compose(&s.type_, &s.extra) {
        let declared = c.edges.get(type_).map(|(e, _)| (e.target.clone(), e.fields.clone())).or_else(|| {
            c.fields.iter().find_map(|(f, (spec, _))| spec.ref_info(f).filter(|r| r.edge == type_).map(|r| (r.target, r.edge_fields)))
        });
        match declared {
            None => ctx.out.warnings.push(format!("edge `{type_}` is not declared for {} (kept)", s.type_)),
            Some((t, fields)) => {
                if !Catalog::satisfies(&d.type_, &d.labels, t.as_deref()) {
                    ctx.out.warnings.push(format!("`{type_}` expects {} but {:?} is a {}", t.unwrap_or_default(), d.name, d.type_));
                }
                let (checked, errors, warnings) = catalog::check_fields(&fields, &props, &format!("edge `{type_}`"));
                if !errors.is_empty() {
                    return invalid(format!("edge `{type_}`: {}", errors.join("; ")));
                }
                ctx.out.warnings.extend(warnings);
                props = checked;
            }
        }
    }
    let dup = sqlx::query("SELECT id FROM edges WHERE src = $1 AND type = $2 AND dst = $3 AND deleted_at IS NULL AND valid_to IS NULL LIMIT 1")
        .bind(s.id)
        .bind(type_)
        .bind(d.id)
        .fetch_optional(&mut **tx)
        .await?;
    if dup.is_some() && vt.is_none() {
        ctx.out.warnings.push(format!("{:?} already {type_} {:?} (skipped)", s.name, d.name));
        return Ok(());
    }
    let id = Uuid::now_v7();
    sqlx::query("INSERT INTO edges (id, src, type, dst, props, valid_from, valid_to) VALUES ($1,$2,$3,$4,$5,$6,$7)")
        .bind(id)
        .bind(s.id)
        .bind(type_)
        .bind(d.id)
        .bind(Value::Object(props.clone()))
        .bind(vf)
        .bind(vt)
        .execute(&mut **tx)
        .await?;
    revision(tx, ctx, "edge", id, "create", None, Some(json!({"src": s.id, "type": type_, "dst": d.id, "props": props, "valid_from": vf, "valid_to": vt}))).await?;
    ctx.nodes.insert(s.id);
    ctx.nodes.insert(d.id);
    let window = match (vf, vt) {
        (None, None) => String::new(),
        (a, b) => format!(" [{} – {}]", a.map(|d| d.to_string()).unwrap_or_default(), b.map(|d| d.to_string()).unwrap_or_default()),
    };
    ctx.out.changes.push(format!("relate {:?} -{type_}-> {:?}{window}", s.name, d.name));
    Ok(())
}
