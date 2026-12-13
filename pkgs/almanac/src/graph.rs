//! Read side of the graph: nodes, edges, events, traversal, history.

use std::collections::{HashMap, HashSet, VecDeque};

use anyhow::{Context, Result, anyhow, bail};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use sqlx::postgres::PgRow;
use sqlx::{PgPool, Postgres, QueryBuilder, Row};
use uuid::Uuid;

pub const MAX_LIMIT: i64 = 500;

pub fn node_json(r: &PgRow) -> Value {
    json!({
        "id": r.get::<Uuid, _>("id"),
        "type": r.get::<String, _>("type"),
        "labels": r.get::<Vec<String>, _>("labels"),
        "name": r.get::<String, _>("name"),
        "aliases": r.get::<Vec<String>, _>("aliases"),
        "props": r.get::<Value, _>("props"),
        "created_at": r.get::<chrono::DateTime<chrono::Utc>, _>("created_at"),
        "updated_at": r.get::<chrono::DateTime<chrono::Utc>, _>("updated_at"),
    })
}

const NODE_COLS: &str = "id, type, labels, name, aliases, props, created_at, updated_at";

/// Accept a UUID, or a name/alias that matches exactly one live node.
pub async fn node_id(pool: &PgPool, s: &str) -> Result<Uuid> {
    if let Ok(id) = s.parse::<Uuid>() {
        return Ok(id);
    }
    let rows = sqlx::query("SELECT id, type FROM nodes WHERE deleted_at IS NULL AND (lower(name) = lower($1) OR lower($1) = ANY (SELECT lower(a) FROM unnest(aliases) a)) LIMIT 5")
        .bind(s)
        .fetch_all(pool)
        .await?;
    match rows.len() {
        1 => Ok(rows[0].get("id")),
        0 => bail!("no node is named `{s}`; use resolve or search to find it"),
        _ => bail!("`{s}` names {} nodes; pass an id (use resolve)", rows.len()),
    }
}

pub async fn get(pool: &PgPool, id: Uuid) -> Result<Value> {
    let row = sqlx::query(sqlx::AssertSqlSafe(format!("SELECT {NODE_COLS} FROM nodes WHERE id = $1 AND deleted_at IS NULL")))
        .bind(id)
        .fetch_optional(pool)
        .await?
        .ok_or_else(|| anyhow!("node {id} not found"))?;
    let mut node = node_json(&row);
    let edges = sqlx::query(
        "SELECT e.id, e.type, e.props, e.valid_from, e.valid_to, 'out' AS dir, n.id AS nid, n.name AS nname, n.type AS ntype
           FROM edges e JOIN nodes n ON n.id = e.dst
          WHERE e.src = $1 AND e.deleted_at IS NULL AND n.deleted_at IS NULL
         UNION ALL
         SELECT e.id, e.type, e.props, e.valid_from, e.valid_to, 'in', n.id, n.name, n.type
           FROM edges e JOIN nodes n ON n.id = e.src
          WHERE e.dst = $1 AND e.deleted_at IS NULL AND n.deleted_at IS NULL
         ORDER BY 2, 8 LIMIT 200",
    )
    .bind(id)
    .fetch_all(pool)
    .await?;
    node["edges"] = edges.iter().map(edge_view).collect();
    node["recent_events"] = Value::Array(events(pool, &EventsQuery { node: Some(id.to_string()), limit: Some(10), ..Default::default() }).await?);
    Ok(node)
}

fn edge_view(r: &PgRow) -> Value {
    json!({
        "id": r.get::<Uuid, _>("id"),
        "type": r.get::<String, _>("type"),
        "direction": r.get::<String, _>("dir"),
        "node": { "id": r.get::<Uuid, _>("nid"), "name": r.get::<String, _>("nname"), "type": r.get::<String, _>("ntype") },
        "props": r.get::<Value, _>("props"),
        "valid_from": r.get::<Option<chrono::NaiveDate>, _>("valid_from"),
        "valid_to": r.get::<Option<chrono::NaiveDate>, _>("valid_to"),
    })
}

#[derive(Debug, Default, Deserialize, schemars::JsonSchema)]
pub struct FindQuery {
    /// Only nodes of this type.
    #[serde(default, rename = "type")]
    pub type_: Option<String>,
    /// Only nodes with this trait (label).
    #[serde(default, rename = "trait")]
    pub trait_: Option<String>,
    /// Filters on props: {"field": value} or {"field": {"lt": value}}; ops: eq ne lt lte gt gte in contains exists.
    #[serde(default)]
    pub r#where: Option<Map<String, Value>>,
    /// Case-insensitive substring of name or aliases.
    #[serde(default)]
    pub name: Option<String>,
    /// A prop name, or name/created_at/updated_at; prefix "-" for descending.
    #[serde(default)]
    pub order_by: Option<String>,
    #[serde(default)]
    pub limit: Option<i64>,
}

fn safe_key(k: &str) -> Result<&str> {
    if crate::catalog::valid_name(k) { Ok(k) } else { bail!("`{k}` is not a valid field name") }
}

pub async fn find(pool: &PgPool, q: &FindQuery) -> Result<Vec<Value>> {
    let mut qb: QueryBuilder<Postgres> = QueryBuilder::new(format!("SELECT {NODE_COLS} FROM nodes WHERE deleted_at IS NULL"));
    if let Some(t) = &q.type_ {
        qb.push(" AND type = ").push_bind(t.clone());
    }
    if let Some(t) = &q.trait_ {
        qb.push(" AND labels @> ARRAY[").push_bind(t.clone()).push("]::text[]");
    }
    if let Some(n) = &q.name {
        qb.push(" AND (name ILIKE '%' || ").push_bind(n.clone()).push(" || '%' OR almanac_join(aliases) ILIKE '%' || ").push_bind(n.clone()).push(" || '%')");
    }
    for (k, cond) in q.r#where.iter().flatten() {
        let key = safe_key(k)?;
        let ops: Vec<(String, Value)> = match cond {
            Value::Object(m) if m.keys().all(|op| ["eq", "ne", "lt", "lte", "gt", "gte", "in", "contains", "exists"].contains(&op.as_str())) && !m.is_empty() => {
                m.iter().map(|(a, b)| (a.clone(), b.clone())).collect()
            }
            other => vec![("eq".into(), other.clone())],
        };
        for (op, v) in ops {
            match op.as_str() {
                // @> also matches a list prop that contains the value.
                "eq" => {
                    qb.push(" AND (props @> jsonb_build_object(").push_bind(key.to_owned()).push(", ").push_bind(v.clone()).push("::jsonb) OR props @> jsonb_build_object(").push_bind(key.to_owned()).push(", jsonb_build_array(").push_bind(v).push("::jsonb)))");
                }
                "ne" => {
                    qb.push(" AND NOT (props @> jsonb_build_object(").push_bind(key.to_owned()).push(", ").push_bind(v).push("::jsonb))");
                }
                "lt" | "lte" | "gt" | "gte" => {
                    let sym = match op.as_str() { "lt" => "<", "lte" => "<=", "gt" => ">", _ => ">=" };
                    // jsonpath compares numbers numerically and strings
                    // lexically, which is right for ISO dates.
                    let path = format!("$.\"{key}\" ? (@ {sym} $v)");
                    qb.push(" AND jsonb_path_exists(props, ").push_bind(path).push("::jsonpath, jsonb_build_object('v', ").push_bind(v).push("::jsonb))");
                }
                "in" => {
                    let Value::Array(_) = v else { bail!("`{k}`: `in` takes a list") };
                    qb.push(" AND (props -> ").push_bind(key.to_owned()).push(") IN (SELECT jsonb_array_elements(").push_bind(v).push("::jsonb))");
                }
                "contains" => {
                    let s = v.as_str().ok_or_else(|| anyhow!("`{k}`: `contains` takes a string"))?.to_owned();
                    qb.push(" AND (props ->> ").push_bind(key.to_owned()).push(") ILIKE '%' || ").push_bind(s).push(" || '%'");
                }
                "exists" => {
                    if v.as_bool().unwrap_or(true) {
                        qb.push(" AND props ? ").push_bind(key.to_owned());
                    } else {
                        qb.push(" AND NOT props ? ").push_bind(key.to_owned());
                    }
                }
                _ => unreachable!(),
            }
        }
    }
    match q.order_by.as_deref() {
        None => {
            qb.push(" ORDER BY name");
        }
        Some(o) => {
            let (desc, field) = o.strip_prefix('-').map_or((false, o), |f| (true, f));
            let dir = if desc { " DESC NULLS LAST" } else { " ASC NULLS LAST" };
            match field {
                "name" | "created_at" | "updated_at" => {
                    qb.push(format!(" ORDER BY {field}{dir}"));
                }
                f => {
                    let key = safe_key(f)?;
                    // jsonb ordering puts numbers in numeric order and strings
                    // (ISO dates) in text order.
                    qb.push(" ORDER BY props -> ").push_bind(key.to_owned()).push(dir);
                }
            }
        }
    }
    let limit = q.limit.unwrap_or(100).clamp(1, MAX_LIMIT);
    qb.push(" LIMIT ").push_bind(limit);
    let rows = qb.build().fetch_all(pool).await?;
    Ok(rows.iter().map(node_json).collect())
}

#[derive(Debug, Default, Deserialize, schemars::JsonSchema)]
pub struct EventsQuery {
    /// Events of this node (id or exact name).
    #[serde(default)]
    pub node: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
    /// Events that reference this node in any role (a vendor, a part).
    #[serde(default, rename = "ref")]
    pub ref_: Option<String>,
    /// ISO date or timestamp, inclusive.
    #[serde(default)]
    pub since: Option<String>,
    #[serde(default)]
    pub until: Option<String>,
    #[serde(default)]
    pub limit: Option<i64>,
}

pub async fn events(pool: &PgPool, q: &EventsQuery) -> Result<Vec<Value>> {
    let mut qb: QueryBuilder<Postgres> = QueryBuilder::new(
        "SELECT ev.id, ev.node_id, n.name AS node_name, ev.kind, ev.at, ev.props, ev.note,
                COALESCE((SELECT jsonb_agg(jsonb_build_object('role', r.role, 'id', r.node_id, 'name', rn.name))
                            FROM event_refs r JOIN nodes rn ON rn.id = r.node_id WHERE r.event_id = ev.id), '[]') AS refs
           FROM events ev JOIN nodes n ON n.id = ev.node_id
          WHERE ev.deleted_at IS NULL",
    );
    if let Some(n) = &q.node {
        let id = node_id(pool, n).await?;
        qb.push(" AND ev.node_id = ").push_bind(id);
    }
    if let Some(r) = &q.ref_ {
        let id = node_id(pool, r).await?;
        qb.push(" AND EXISTS (SELECT 1 FROM event_refs r WHERE r.event_id = ev.id AND r.node_id = ").push_bind(id).push(")");
    }
    if let Some(k) = &q.kind {
        qb.push(" AND ev.kind = ").push_bind(k.clone());
    }
    if let Some(s) = &q.since {
        let t = crate::catalog::parse_when(s).ok_or_else(|| anyhow!("since: not a date"))?;
        // A bare date means from the start of that day.
        let t = if s.len() == 10 { t - chrono::Duration::hours(12) } else { t };
        qb.push(" AND ev.at >= ").push_bind(t);
    }
    if let Some(s) = &q.until {
        let t = crate::catalog::parse_when(s).ok_or_else(|| anyhow!("until: not a date"))?;
        let t = if s.len() == 10 { t + chrono::Duration::hours(12) } else { t };
        qb.push(" AND ev.at <= ").push_bind(t);
    }
    qb.push(" ORDER BY ev.at DESC LIMIT ").push_bind(q.limit.unwrap_or(50).clamp(1, MAX_LIMIT));
    let rows = qb.build().fetch_all(pool).await?;
    Ok(rows
        .iter()
        .map(|r| {
            json!({
                "id": r.get::<Uuid, _>("id"),
                "node_id": r.get::<Uuid, _>("node_id"),
                "node_name": r.get::<String, _>("node_name"),
                "kind": r.get::<String, _>("kind"),
                "at": r.get::<chrono::DateTime<chrono::Utc>, _>("at"),
                "props": r.get::<Value, _>("props"),
                "note": r.get::<String, _>("note"),
                "refs": r.get::<Value, _>("refs"),
            })
        })
        .collect())
}

#[derive(Debug, Default, Deserialize, schemars::JsonSchema)]
pub struct NeighborsQuery {
    /// Node id or exact name.
    pub id: String,
    /// Only these edge types (a string or a list).
    #[serde(default)]
    pub edge: Option<Value>,
    /// out, in or both (default both).
    #[serde(default)]
    pub direction: Option<String>,
    /// 1-3, default 1.
    #[serde(default)]
    pub depth: Option<u32>,
    /// Only edges valid on this date.
    #[serde(default)]
    pub as_of: Option<String>,
}

struct EdgeRow {
    id: Uuid,
    src: Uuid,
    ty: String,
    dst: Uuid,
    valid_from: Option<chrono::NaiveDate>,
    valid_to: Option<chrono::NaiveDate>,
}

async fn edges_touching(pool: &PgPool, ids: &[Uuid], types: &Option<Vec<String>>, dir: &str, as_of: Option<chrono::NaiveDate>) -> Result<Vec<EdgeRow>> {
    let cond = match dir {
        "out" => "e.src = ANY($1)",
        "in" => "e.dst = ANY($1)",
        _ => "(e.src = ANY($1) OR e.dst = ANY($1))",
    };
    let rows = sqlx::query(sqlx::AssertSqlSafe(format!(
        "SELECT e.id, e.src, e.type, e.dst, e.valid_from, e.valid_to FROM edges e
           JOIN nodes s ON s.id = e.src AND s.deleted_at IS NULL
           JOIN nodes d ON d.id = e.dst AND d.deleted_at IS NULL
          WHERE e.deleted_at IS NULL AND {cond}
            AND ($2::text[] IS NULL OR e.type = ANY($2))
            AND ($3::date IS NULL OR ((e.valid_from IS NULL OR e.valid_from <= $3) AND (e.valid_to IS NULL OR e.valid_to >= $3)))
          LIMIT 2000"
    )))
    .bind(ids)
    .bind(types.clone())
    .bind(as_of)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .iter()
        .map(|r| EdgeRow { id: r.get("id"), src: r.get("src"), ty: r.get("type"), dst: r.get("dst"), valid_from: r.get("valid_from"), valid_to: r.get("valid_to") })
        .collect())
}

async fn graph_json(pool: &PgPool, depths: &HashMap<Uuid, u32>, edges: &[EdgeRow]) -> Result<Value> {
    let ids: Vec<Uuid> = depths.keys().copied().collect();
    let rows = sqlx::query("SELECT id, name, type FROM nodes WHERE id = ANY($1)").bind(&ids).fetch_all(pool).await?;
    let mut nodes: Vec<Value> = rows
        .iter()
        .map(|r| {
            let id: Uuid = r.get("id");
            json!({"id": id, "name": r.get::<String, _>("name"), "type": r.get::<String, _>("type"), "depth": depths[&id]})
        })
        .collect();
    nodes.sort_by_key(|n| n["depth"].as_u64());
    let edges: Vec<Value> = edges
        .iter()
        .map(|e| json!({"id": e.id, "src": e.src, "type": e.ty, "dst": e.dst, "valid_from": e.valid_from, "valid_to": e.valid_to}))
        .collect();
    Ok(json!({"nodes": nodes, "edges": edges}))
}

fn edge_types(v: &Option<Value>) -> Result<Option<Vec<String>>> {
    match v {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(vec![s.clone()])),
        Some(Value::Array(a)) => Ok(Some(a.iter().map(|x| x.as_str().map(str::to_owned).ok_or_else(|| anyhow!("edge: strings only"))).collect::<Result<_>>()?)),
        _ => bail!("edge: a string or a list of strings"),
    }
}

pub async fn neighbors(pool: &PgPool, q: &NeighborsQuery) -> Result<Value> {
    let start = node_id(pool, &q.id).await?;
    let types = edge_types(&q.edge)?;
    let dir = q.direction.clone().unwrap_or_else(|| "both".into());
    let as_of = q.as_of.as_deref().map(|s| chrono::NaiveDate::parse_from_str(s.get(..10).unwrap_or(s), "%Y-%m-%d")).transpose().context("as_of")?;
    let depth = q.depth.unwrap_or(1).clamp(1, 3);
    let mut depths = HashMap::from([(start, 0u32)]);
    let mut frontier = vec![start];
    let mut all_edges = Vec::new();
    let mut seen_edges = HashSet::new();
    for d in 1..=depth {
        if frontier.is_empty() {
            break;
        }
        let edges = edges_touching(pool, &frontier, &types, &dir, as_of).await?;
        let mut next = Vec::new();
        for e in edges {
            for other in [e.src, e.dst] {
                if let std::collections::hash_map::Entry::Vacant(v) = depths.entry(other) {
                    v.insert(d);
                    next.push(other);
                }
            }
            if seen_edges.insert(e.id) {
                all_edges.push(e);
            }
        }
        frontier = next;
        if depths.len() > 1000 {
            break;
        }
    }
    graph_json(pool, &depths, &all_edges).await
}

pub async fn path(pool: &PgPool, from: &str, to: &str, max_depth: Option<u32>) -> Result<Value> {
    let a = node_id(pool, from).await?;
    let b = node_id(pool, to).await?;
    let max = max_depth.unwrap_or(4).clamp(1, 6);
    let mut parent: HashMap<Uuid, Option<EdgeRow>> = HashMap::from([(a, None)]);
    let mut frontier = VecDeque::from([a]);
    'outer: for _ in 0..max {
        let ids: Vec<Uuid> = frontier.drain(..).collect();
        if ids.is_empty() {
            break;
        }
        for e in edges_touching(pool, &ids, &None, "both", None).await? {
            let (from_n, to_n) = if ids.contains(&e.src) { (e.src, e.dst) } else { (e.dst, e.src) };
            let _ = from_n;
            if parent.contains_key(&to_n) {
                continue;
            }
            frontier.push_back(to_n);
            let done = to_n == b;
            parent.insert(to_n, Some(e));
            if done {
                break 'outer;
            }
        }
    }
    if !parent.contains_key(&b) {
        return Ok(Value::Null);
    }
    let mut edges = Vec::new();
    let mut depths = HashMap::new();
    let mut cur = b;
    let mut chain = vec![b];
    while let Some(Some(e)) = parent.remove(&cur) {
        let prev = if e.src == cur { e.dst } else { e.src };
        edges.push(e);
        chain.push(prev);
        cur = prev;
    }
    chain.reverse();
    for (i, id) in chain.iter().enumerate() {
        depths.insert(*id, i as u32);
    }
    edges.reverse();
    graph_json(pool, &depths, &edges).await
}

pub async fn history(pool: &PgPool, id: &str, limit: Option<i64>) -> Result<Vec<Value>> {
    let rows = sqlx::query("SELECT id, entity_kind, entity_id, op, before, after, actor, reason, at FROM revisions WHERE entity_id = $1 ORDER BY id DESC LIMIT $2")
        .bind(id)
        .bind(limit.unwrap_or(50).clamp(1, MAX_LIMIT))
        .fetch_all(pool)
        .await?;
    Ok(rows
        .iter()
        .map(|r| {
            json!({
                "id": r.get::<i64, _>("id"),
                "entity_kind": r.get::<String, _>("entity_kind"),
                "entity_id": r.get::<String, _>("entity_id"),
                "op": r.get::<String, _>("op"),
                "before": r.get::<Option<Value>, _>("before"),
                "after": r.get::<Option<Value>, _>("after"),
                "actor": r.get::<String, _>("actor"),
                "reason": r.get::<String, _>("reason"),
                "at": r.get::<chrono::DateTime<chrono::Utc>, _>("at"),
            })
        })
        .collect())
}

/// Collect every UUID that appears in a JSON value under an "id"/"node_id"
/// key: used to report which records an answer was built from.
pub fn collect_ids(v: &Value, out: &mut Vec<String>) {
    match v {
        Value::Object(m) => {
            for (k, x) in m {
                if (k == "id" || k == "node_id")
                    && let Some(s) = x.as_str()
                    && s.parse::<Uuid>().is_ok()
                    && !out.iter().any(|o| o == s)
                {
                    out.push(s.to_owned());
                }
                collect_ids(x, out);
            }
        }
        Value::Array(a) => a.iter().for_each(|x| collect_ids(x, out)),
        _ => {}
    }
}
