//! The catalog: composable traits and the types built from them.
//!
//! A trait is a small reusable shape (fields, declared edges, event kinds); a
//! type is a list of traits plus fields of its own. Composition is checked
//! once, when the catalog is built: an unknown trait, a cycle or two traits
//! declaring the same field differently is an error. Validation of props is
//! deliberately loose: unknown fields are kept and reported as warnings, so
//! the catalog can lag behind what gets recorded.

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum FieldKind {
    String,
    Number,
    Integer,
    Boolean,
    Date,
    Datetime,
    Enum,
    List,
    Object,
    Ref,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, schemars::JsonSchema)]
pub struct FieldSpec {
    #[serde(rename = "type")]
    pub kind: FieldKind,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    /// Allowed values, for `enum`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub values: Vec<String>,
    /// Element spec, for `list`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub items: Option<Box<FieldSpec>>,
    /// For `ref`: the type or trait the target node should have (any if absent).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    /// For `ref`: the edge type the field is stored as (defaults to the field name).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edge: Option<String>,
}

impl FieldSpec {
    /// For a ref field (or a list of refs): (edge type, target, is_list).
    pub fn ref_info(&self, field: &str) -> Option<(String, Option<String>, bool)> {
        match self.kind {
            FieldKind::Ref => Some((self.edge.clone().unwrap_or_else(|| field.to_owned()), self.target.clone(), false)),
            FieldKind::List => {
                let it = self.items.as_ref()?;
                (it.kind == FieldKind::Ref).then(|| (it.edge.clone().unwrap_or_else(|| field.to_owned()), it.target.clone(), true))
            }
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, schemars::JsonSchema)]
pub struct EdgeSpec {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, schemars::JsonSchema)]
pub struct EventSpec {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    #[serde(default)]
    pub fields: BTreeMap<String, FieldSpec>,
    /// Role -> type or trait of the referenced node ("" for any).
    #[serde(default)]
    pub refs: BTreeMap<String, String>,
}

/// A trait or a type definition: the same shape, a type is just named and used.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, schemars::JsonSchema)]
pub struct Shape {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    /// Traits this one is built from.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub traits: Vec<String>,
    #[serde(default)]
    pub fields: BTreeMap<String, FieldSpec>,
    /// Edges that are not ref fields (person knows person).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub edges: BTreeMap<String, EdgeSpec>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub events: BTreeMap<String, EventSpec>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CatalogFile {
    #[serde(default)]
    pub traits: BTreeMap<String, Shape>,
    #[serde(default)]
    pub types: BTreeMap<String, Shape>,
}

/// A type (or a node's type plus extra traits) with everything merged in.
#[derive(Debug, Clone, Serialize)]
pub struct Composed {
    pub name: String,
    /// Every trait included, transitively.
    pub labels: Vec<String>,
    /// field -> (spec, where it came from)
    pub fields: BTreeMap<String, (FieldSpec, String)>,
    pub edges: BTreeMap<String, (EdgeSpec, String)>,
    pub events: BTreeMap<String, (EventSpec, String)>,
}

#[derive(Debug, Clone, Default)]
pub struct Catalog {
    pub traits: BTreeMap<String, Shape>,
    pub types: BTreeMap<String, Shape>,
    pub composed: BTreeMap<String, Composed>,
}

pub fn valid_name(s: &str) -> bool {
    let mut c = s.chars();
    matches!(c.next(), Some(ch) if ch.is_ascii_lowercase()) && c.all(|ch| ch.is_ascii_lowercase() || ch.is_ascii_digit() || ch == '_')
}

impl Catalog {
    pub fn build(traits: BTreeMap<String, Shape>, types: BTreeMap<String, Shape>) -> Result<Self, Vec<String>> {
        let mut cat = Catalog { traits, types, composed: BTreeMap::new() };
        let mut errors = Vec::new();
        for name in cat.traits.keys().chain(cat.types.keys()) {
            if !valid_name(name) {
                errors.push(format!("`{name}`: names are lowercase snake_case"));
            }
        }
        // Traits must compose on their own too, even if no type uses them yet.
        for name in cat.traits.keys() {
            if let Err(e) = cat.compose_shape(name, &cat.traits[name], &[]) {
                errors.extend(e.into_iter().map(|e| format!("trait {name}: {e}")));
            }
        }
        let mut composed = BTreeMap::new();
        for (name, shape) in &cat.types {
            match cat.compose_shape(name, shape, &[]) {
                Ok(c) => {
                    composed.insert(name.clone(), c);
                }
                Err(e) => errors.extend(e.into_iter().map(|e| format!("type {name}: {e}"))),
            }
        }
        cat.composed = composed;
        if errors.is_empty() { Ok(cat) } else { Err(errors) }
    }

    pub fn from_files(files: &[CatalogFile]) -> Result<Self, Vec<String>> {
        let mut traits = BTreeMap::new();
        let mut types = BTreeMap::new();
        for f in files {
            traits.extend(f.traits.clone());
            types.extend(f.types.clone());
        }
        Self::build(traits, types)
    }

    /// Compose a type with extra traits (a node can carry traits its type lacks).
    pub fn compose(&self, type_name: &str, extra: &[String]) -> Result<Composed, Vec<String>> {
        let shape = self.types.get(type_name).ok_or_else(|| vec![format!("unknown type `{type_name}`")])?;
        if extra.is_empty()
            && let Some(c) = self.composed.get(type_name)
        {
            return Ok(c.clone());
        }
        self.compose_shape(type_name, shape, extra)
    }

    fn compose_shape(&self, name: &str, shape: &Shape, extra: &[String]) -> Result<Composed, Vec<String>> {
        let mut out = Composed { name: name.to_owned(), labels: Vec::new(), fields: BTreeMap::new(), edges: BTreeMap::new(), events: BTreeMap::new() };
        let mut errors = Vec::new();
        let mut seen = BTreeSet::new();
        let mut stack = Vec::new();
        let roots: Vec<String> = shape.traits.iter().chain(extra.iter()).cloned().collect();
        for t in &roots {
            self.collect(t, &mut out, &mut seen, &mut stack, &mut errors);
        }
        merge(&mut out, name, shape, &mut errors);
        if errors.is_empty() { Ok(out) } else { Err(errors) }
    }

    fn collect(&self, t: &str, out: &mut Composed, seen: &mut BTreeSet<String>, stack: &mut Vec<String>, errors: &mut Vec<String>) {
        if stack.iter().any(|s| s == t) {
            errors.push(format!("trait cycle: {} -> {t}", stack.join(" -> ")));
            return;
        }
        if !seen.insert(t.to_owned()) {
            return;
        }
        let Some(shape) = self.traits.get(t) else {
            errors.push(format!("unknown trait `{t}`"));
            return;
        };
        stack.push(t.to_owned());
        for sub in &shape.traits {
            self.collect(sub, out, seen, stack, errors);
        }
        stack.pop();
        out.labels.push(t.to_owned());
        merge(out, t, shape, errors);
    }

    /// Does a node with this type and these labels satisfy a ref target?
    pub fn satisfies(node_type: &str, labels: &[String], target: Option<&str>) -> bool {
        match target {
            None | Some("") => true,
            Some(t) => node_type == t || labels.iter().any(|l| l == t),
        }
    }

    pub fn to_json(&self) -> Value {
        serde_json::json!({
            "traits": self.traits,
            "types": self.types.iter().map(|(n, s)| {
                let c = &self.composed[n];
                (n.clone(), serde_json::json!({
                    "description": s.description,
                    "traits": c.labels,
                    "fields": c.fields.iter().map(|(f, (spec, from))| (f.clone(), serde_json::json!({"spec": spec, "from": from}))).collect::<Map<_, _>>(),
                    "edges": c.edges.iter().map(|(e, (spec, from))| (e.clone(), serde_json::json!({"spec": spec, "from": from}))).collect::<Map<_, _>>(),
                    "events": c.events.iter().map(|(e, (spec, from))| (e.clone(), serde_json::json!({"spec": spec, "from": from}))).collect::<Map<_, _>>(),
                }))
            }).collect::<Map<_, _>>(),
        })
    }

    /// A compact text outline for prompts.
    pub fn outline(&self) -> String {
        let mut s = String::from("Traits:\n");
        for (n, t) in &self.traits {
            let fields: Vec<String> = t.fields.iter().map(|(f, spec)| field_brief(f, spec)).collect();
            s.push_str(&format!("- {n}: {} [{}]", t.description, fields.join(", ")));
            if !t.events.is_empty() {
                s.push_str(&format!(" events: {}", t.events.keys().cloned().collect::<Vec<_>>().join(", ")));
            }
            s.push('\n');
        }
        s.push_str("\nTypes:\n");
        for (n, t) in &self.types {
            let own: Vec<String> = t.fields.iter().map(|(f, spec)| field_brief(f, spec)).collect();
            s.push_str(&format!("- {n} = {} + [{}]: {}", self.composed[n].labels.join(" + "), own.join(", "), t.description));
            if !t.edges.is_empty() {
                s.push_str(&format!(" edges: {}", t.edges.keys().cloned().collect::<Vec<_>>().join(", ")));
            }
            s.push('\n');
        }
        s
    }
}

fn field_brief(f: &str, spec: &FieldSpec) -> String {
    match spec.ref_info(f) {
        Some((edge, target, list)) => format!("{f}: ref{}{} (edge {edge})", if list { "[]" } else { "" }, target.map(|t| format!("<{t}>")).unwrap_or_default()),
        None => format!("{f}: {}", kind_name(spec)),
    }
}

fn kind_name(spec: &FieldSpec) -> String {
    match spec.kind {
        FieldKind::List => format!("{}[]", spec.items.as_ref().map(|i| kind_name(i)).unwrap_or_else(|| "any".into())),
        FieldKind::Enum => spec.values.join("|"),
        ref k => serde_json::to_value(k).ok().and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default(),
    }
}

fn merge(out: &mut Composed, from: &str, shape: &Shape, errors: &mut Vec<String>) {
    for (f, spec) in &shape.fields {
        if !valid_name(f) {
            errors.push(format!("field `{f}` in {from}: names are lowercase snake_case"));
        }
        match out.fields.get(f) {
            Some((existing, other)) if existing != spec => errors.push(format!("field `{f}` declared differently by {other} and {from}")),
            Some(_) => {}
            None => {
                out.fields.insert(f.clone(), (spec.clone(), from.to_owned()));
            }
        }
    }
    for (e, spec) in &shape.edges {
        match out.edges.get(e) {
            Some((existing, other)) if existing != spec => errors.push(format!("edge `{e}` declared differently by {other} and {from}")),
            Some(_) => {}
            None => {
                out.edges.insert(e.clone(), (spec.clone(), from.to_owned()));
            }
        }
    }
    for (k, spec) in &shape.events {
        match out.events.get(k) {
            Some((existing, other)) if existing != spec => errors.push(format!("event kind `{k}` declared differently by {other} and {from}")),
            Some(_) => {}
            None => {
                out.events.insert(k.clone(), (spec.clone(), from.to_owned()));
            }
        }
    }
}

/// Result of checking props against a composed type.
#[derive(Debug, Default)]
pub struct Checked {
    /// Props to store (ref fields removed).
    pub props: Map<String, Value>,
    /// Ref fields found: (field, edge type, target, values). Null value = clear.
    pub refs: Vec<(String, String, Option<String>, Vec<String>)>,
    pub errors: Vec<String>,
    pub warnings: Vec<String>,
}

pub fn check_props(c: &Composed, props: &Map<String, Value>) -> Checked {
    let mut out = Checked::default();
    for (k, v) in props {
        match c.fields.get(k) {
            None => {
                if !valid_name(k) {
                    out.errors.push(format!("prop `{k}`: names are lowercase snake_case"));
                    continue;
                }
                out.warnings.push(format!("`{k}` is not a field of {} (kept)", c.name));
                out.props.insert(k.clone(), v.clone());
            }
            Some((spec, _)) => {
                if let Some((edge, target, list)) = spec.ref_info(k) {
                    let ids = match v {
                        Value::Null => vec![],
                        Value::String(s) if !list => vec![s.clone()],
                        Value::Array(a) if list => {
                            let ids: Vec<String> = a.iter().filter_map(|x| x.as_str().map(str::to_owned)).collect();
                            if ids.len() != a.len() {
                                out.errors.push(format!("`{k}`: expected a list of node ids"));
                                continue;
                            }
                            ids
                        }
                        _ => {
                            out.errors.push(format!("`{k}`: expected {}", if list { "a list of node ids" } else { "a node id" }));
                            continue;
                        }
                    };
                    out.refs.push((k.clone(), edge, target, ids));
                    continue;
                }
                if v.is_null() {
                    out.props.insert(k.clone(), Value::Null);
                    continue;
                }
                match check_value(spec, v) {
                    Ok(v) => {
                        out.props.insert(k.clone(), v);
                    }
                    Err(e) => out.errors.push(format!("`{k}`: {e}")),
                }
            }
        }
    }
    out
}

pub fn check_event(c: &Composed, kind: &str, props: &Map<String, Value>) -> (Map<String, Value>, Vec<String>, Vec<String>) {
    let mut errors = Vec::new();
    let mut warnings = Vec::new();
    let mut outp = Map::new();
    let spec = c.events.get(kind).map(|(s, _)| s);
    if spec.is_none() {
        warnings.push(format!("event kind `{kind}` is not declared for {} (kept)", c.name));
    }
    for (k, v) in props {
        match spec.and_then(|s| s.fields.get(k)) {
            Some(fs) => match check_value(fs, v) {
                Ok(v) => {
                    outp.insert(k.clone(), v);
                }
                Err(e) => errors.push(format!("`{k}`: {e}")),
            },
            None => {
                if spec.is_some() {
                    warnings.push(format!("`{k}` is not a field of event `{kind}` (kept)"));
                }
                outp.insert(k.clone(), v.clone());
            }
        }
    }
    (outp, errors, warnings)
}

/// Check (and lightly normalise) one value. Dates accept a full timestamp and
/// keep the date part.
pub fn check_value(spec: &FieldSpec, v: &Value) -> Result<Value, String> {
    match spec.kind {
        FieldKind::String => v.as_str().map(|_| v.clone()).ok_or_else(|| "expected a string".into()),
        FieldKind::Number => match v {
            Value::Number(_) => Ok(v.clone()),
            Value::String(s) => s.trim().trim_start_matches('$').replace(',', "").parse::<f64>().map(|n| serde_json::json!(n)).map_err(|_| "expected a number".into()),
            _ => Err("expected a number".into()),
        },
        FieldKind::Integer => match v {
            Value::Number(n) if n.is_i64() || n.is_u64() => Ok(v.clone()),
            Value::Number(n) if n.as_f64().is_some_and(|f| f.fract() == 0.0) => Ok(serde_json::json!(n.as_f64().unwrap_or(0.0) as i64)),
            Value::String(s) => s.trim().replace(',', "").parse::<i64>().map(|n| serde_json::json!(n)).map_err(|_| "expected an integer".into()),
            _ => Err("expected an integer".into()),
        },
        FieldKind::Boolean => v.as_bool().map(|_| v.clone()).ok_or_else(|| "expected true or false".into()),
        FieldKind::Date => {
            let s = v.as_str().ok_or("expected a date (YYYY-MM-DD)")?;
            let d = s.get(..10).unwrap_or(s);
            chrono::NaiveDate::parse_from_str(d, "%Y-%m-%d").map(|d| Value::String(d.to_string())).map_err(|_| "expected a date (YYYY-MM-DD)".into())
        }
        FieldKind::Datetime => {
            let s = v.as_str().ok_or("expected an RFC 3339 timestamp")?;
            parse_when(s).map(|t| Value::String(t.to_rfc3339())).ok_or_else(|| "expected an RFC 3339 timestamp or a date".into())
        }
        FieldKind::Enum => {
            let s = v.as_str().ok_or("expected a string")?;
            if spec.values.iter().any(|x| x == s) { Ok(v.clone()) } else { Err(format!("expected one of {}", spec.values.join(", "))) }
        }
        FieldKind::List => {
            let a = match v {
                Value::Array(a) => a.clone(),
                // A single value for a list field is a one-element list.
                other => vec![other.clone()],
            };
            match &spec.items {
                None => Ok(Value::Array(a)),
                Some(it) => a.iter().map(|x| check_value(it, x)).collect::<Result<Vec<_>, _>>().map(Value::Array),
            }
        }
        FieldKind::Object => v.as_object().map(|_| v.clone()).ok_or_else(|| "expected an object".into()),
        FieldKind::Ref => v.as_str().map(|_| v.clone()).ok_or_else(|| "expected a node id".into()),
    }
}

pub fn parse_when(s: &str) -> Option<chrono::DateTime<chrono::Utc>> {
    if let Ok(t) = chrono::DateTime::parse_from_rfc3339(s) {
        return Some(t.with_timezone(&chrono::Utc));
    }
    if let Ok(t) = chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S") {
        return Some(t.and_utc());
    }
    if let Ok(t) = chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%d %H:%M") {
        return Some(t.and_utc());
    }
    chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d").ok().and_then(|d| d.and_hms_opt(12, 0, 0)).map(|t| t.and_utc())
}

// ---------------------------------------------------------------------------
// TypeScript declarations for the sandbox SDK.

fn ts_type(spec: &FieldSpec) -> String {
    match spec.kind {
        FieldKind::String | FieldKind::Date | FieldKind::Datetime | FieldKind::Ref => "string".into(),
        FieldKind::Number | FieldKind::Integer => "number".into(),
        FieldKind::Boolean => "boolean".into(),
        FieldKind::Enum if !spec.values.is_empty() => spec.values.iter().map(|v| format!("{v:?}")).collect::<Vec<_>>().join(" | "),
        FieldKind::Enum => "string".into(),
        FieldKind::List => format!("({})[]", spec.items.as_ref().map(|i| ts_type(i)).unwrap_or_else(|| "unknown".into())),
        FieldKind::Object => "Record<string, unknown>".into(),
    }
}

fn ts_ident(name: &str) -> String {
    name.split('_').map(|p| {
        let mut c = p.chars();
        c.next().map(|f| f.to_ascii_uppercase().to_string() + c.as_str()).unwrap_or_default()
    }).collect()
}

fn ts_props(name: &str, fields: &BTreeMap<String, FieldSpec>, out: &mut String) {
    out.push_str(&format!("export interface {name} {{\n"));
    for (f, spec) in fields {
        if let Some((edge, target, list)) = spec.ref_info(f) {
            out.push_str(&format!(
                "  // {f}: ref{} -> {} (stored as edge `{edge}`; set it via propose.upsertNode props, read it from edges)\n",
                if list { " list" } else { "" },
                target.unwrap_or_else(|| "any".into())
            ));
            continue;
        }
        if !spec.description.is_empty() {
            out.push_str(&format!("  /** {} */\n", spec.description));
        }
        let ty = ts_type(spec);
        let ty = match spec.kind {
            FieldKind::Date => format!("{ty} /* YYYY-MM-DD */"),
            _ => ty,
        };
        out.push_str(&format!("  {f}?: {ty};\n"));
    }
    out.push_str("  [extra: string]: unknown;\n}\n");
}

pub fn typescript(cat: &Catalog) -> String {
    let mut out = String::from(include_str!("../sdk/api.d.ts"));
    out.push_str("\n// ---- catalog (generated) ----\n\n");
    for (n, t) in &cat.traits {
        if !t.description.is_empty() {
            out.push_str(&format!("/** trait {n}: {} */\n", t.description));
        }
        let mut fields = BTreeMap::new();
        // A trait's props include those of the traits it is built from.
        if let Ok(c) = cat.compose_shape(n, t, &[]) {
            for (f, (spec, _)) in c.fields {
                fields.insert(f, spec);
            }
        }
        // Trait and type names live in separate namespaces (there is a trait
        // `component` and a type `component`), so their interfaces differ.
        ts_props(&format!("{}TraitProps", ts_ident(n)), &fields, &mut out);
        out.push_str(&format!("export interface {}Trait extends NodeBase {{ props: {}TraitProps }}\n\n", ts_ident(n), ts_ident(n)));
    }
    let mut type_entries = Vec::new();
    for (n, t) in &cat.types {
        let c = &cat.composed[n];
        let fields: BTreeMap<String, FieldSpec> = c.fields.iter().map(|(f, (s, _))| (f.clone(), s.clone())).collect();
        let id = ts_ident(n);
        out.push_str(&format!("/** type {n} = {}: {} */\n", c.labels.join(" + "), t.description));
        ts_props(&format!("{id}Props"), &fields, &mut out);
        let events: Vec<String> = c.events.keys().map(|k| format!("{k:?}")).collect();
        out.push_str(&format!("export interface {id}Node extends NodeBase {{ type: {n:?}; props: {id}Props }}\n"));
        if !events.is_empty() {
            out.push_str(&format!("// {n} event kinds: {}\n", events.join(", ")));
        }
        out.push('\n');
        type_entries.push((n.clone(), id));
    }
    out.push_str("export interface TypeMap {\n");
    for (n, id) in &type_entries {
        out.push_str(&format!("  {n}: {id}Node;\n"));
    }
    out.push_str("}\nexport interface TraitMap {\n");
    for n in cat.traits.keys() {
        out.push_str(&format!("  {n}: {}Trait;\n", ts_ident(n)));
    }
    out.push_str("}\n");
    let any: Vec<String> = type_entries.iter().map(|(_, id)| format!("{id}Node")).collect();
    out.push_str(&format!("export type AnyNode = {};\n", if any.is_empty() { "NodeBase".into() } else { any.join(" | ") }));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn core() -> Catalog {
        let f: CatalogFile = serde_json::from_str(include_str!("../catalog/core.json")).unwrap();
        Catalog::from_files(&[f]).unwrap()
    }

    #[test]
    fn core_catalog_composes() {
        let c = core();
        let a = &c.composed["appliance"];
        assert_eq!(a.labels, vec!["purchasable", "located", "maintainable", "tagged"]);
        assert!(a.fields.contains_key("warranty_until"));
        assert!(a.events.contains_key("maintenance"));
    }

    #[test]
    fn conflicts_are_rejected() {
        let mut f: CatalogFile = serde_json::from_str(include_str!("../catalog/core.json")).unwrap();
        let mut bad = Shape::default();
        bad.fields.insert("price".into(), FieldSpec { kind: FieldKind::String, description: String::new(), values: vec![], items: None, target: None, edge: None });
        f.traits.insert("pricey".into(), bad);
        f.types.get_mut("appliance").unwrap().traits.push("pricey".into());
        let err = Catalog::from_files(&[f]).unwrap_err();
        assert!(err.iter().any(|e| e.contains("price")), "{err:?}");
    }

    #[test]
    fn cycles_are_rejected() {
        let mut f = CatalogFile::default();
        f.traits.insert("a".into(), Shape { traits: vec!["b".into()], ..Default::default() });
        f.traits.insert("b".into(), Shape { traits: vec!["a".into()], ..Default::default() });
        assert!(Catalog::from_files(&[f]).is_err());
    }

    #[test]
    fn props_are_checked() {
        let c = core();
        let a = &c.composed["appliance"];
        let props = serde_json::json!({"price": "$1,299.00", "purchased_on": "2021-03-04T10:00:00Z", "location": "tmp:kitchen", "colour": "steel"});
        let r = check_props(a, props.as_object().unwrap());
        assert!(r.errors.is_empty(), "{:?}", r.errors);
        assert_eq!(r.props["price"], serde_json::json!(1299.0));
        assert_eq!(r.props["purchased_on"], "2021-03-04");
        assert_eq!(r.refs[0].1, "located_in");
        assert_eq!(r.warnings.len(), 1);
    }

    #[test]
    fn typescript_mentions_types() {
        let ts = typescript(&core());
        assert!(ts.contains("export interface ApplianceNode"));
        assert!(ts.contains("purchasable: PurchasableTrait"));
    }
}
