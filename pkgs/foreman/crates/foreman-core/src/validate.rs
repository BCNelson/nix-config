//! Static validation: everything that can be checked without the step-kind
//! registry or an expression engine. Collects every problem instead of stopping
//! at the first, so `foreman validate` (and agents writing workflows) get the
//! whole list in one go.

use std::collections::{HashMap, HashSet};
use std::fmt;

use petgraph::algo::toposort;
use petgraph::graphmap::DiGraphMap;

use crate::expr::{check_template, compile_cel};
use crate::{Step, Trigger, Workflow};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationError {
    /// Where, e.g. `steps[fix].needs`.
    pub path: String,
    pub message: String,
}

impl fmt::Display for ValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.path, self.message)
    }
}

struct Errors(Vec<ValidationError>);

impl Errors {
    fn push(&mut self, path: impl Into<String>, message: impl Into<String>) {
        self.0.push(ValidationError {
            path: path.into(),
            message: message.into(),
        });
    }
}

/// `[a-z0-9][a-z0-9_-]*`: safe in URLs, scopes (`workflow:<name>:trigger`),
/// CEL (`steps.<id>` -- hyphens need `steps["a-b"]` there) and branch names.
pub(crate) fn is_ident(s: &str) -> bool {
    let mut chars = s.chars();
    matches!(chars.next(), Some(c) if c.is_ascii_lowercase() || c.is_ascii_digit())
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_' || c == '-')
}

/// `ns.name`, `ns.sub.name`, optionally `@<version>`; or `sdk:<worker>/<fn>`.
fn is_kind(s: &str) -> bool {
    if let Some(rest) = s.strip_prefix("sdk:") {
        return matches!(rest.split_once('/'), Some((w, f)) if is_ident(w) && is_ident(f));
    }
    let (name, version) = match s.split_once('@') {
        Some((n, v)) => (n, Some(v)),
        None => (s, None),
    };
    if let Some(v) = version
        && (v.is_empty() || !v.chars().all(|c| c.is_ascii_digit()))
    {
        return false;
    }
    !name.is_empty() && name.split('.').all(is_ident)
}

fn check_cel(errs: &mut Errors, path: String, expr: &str) {
    if let Err(e) = compile_cel(expr) {
        errs.push(path, e.to_string());
    }
}

fn check_templates(errs: &mut Errors, path: &str, v: &serde_json::Value) {
    match v {
        serde_json::Value::String(s) if s.contains("{{") || s.contains("{%") => {
            if let Err(e) = check_template(s) {
                errs.push(path, e.to_string());
            }
        }
        serde_json::Value::Array(a) => a.iter().enumerate().for_each(|(i, x)| check_templates(errs, &format!("{path}[{i}]"), x)),
        serde_json::Value::Object(m) => m.iter().for_each(|(k, x)| check_templates(errs, &format!("{path}.{k}"), x)),
        _ => {}
    }
}

fn check_duration(errs: &mut Errors, path: String, value: &str) {
    match humantime::parse_duration(value) {
        Ok(d) if d.is_zero() => errs.push(path, "duration must be greater than zero"),
        Ok(_) => {}
        Err(e) => errs.push(path, format!("invalid duration `{value}`: {e}")),
    }
}

pub fn validate(wf: &Workflow) -> Result<(), Vec<ValidationError>> {
    let mut errs = Errors(Vec::new());

    if !is_ident(&wf.name) {
        errs.push("name", format!("`{}` must match [a-z0-9][a-z0-9_-]*", wf.name));
    }
    if wf.steps.is_empty() {
        errs.push("steps", "a workflow needs at least one step");
    }

    for (i, t) in wf.triggers.iter().enumerate() {
        match t {
            Trigger::Cron { schedule, .. } if schedule.trim().is_empty() => {
                errs.push(format!("triggers[{i}].cron.schedule"), "must not be empty");
            }
            Trigger::Event { key, .. } if key.trim().is_empty() => {
                errs.push(format!("triggers[{i}].event.key"), "must not be empty");
            }
            _ => {}
        }
    }

    for (i, t) in wf.triggers.iter().enumerate() {
        if let Trigger::Webhook { filter: Some(f), .. } | Trigger::Event { filter: Some(f), .. } = t {
            check_cel(&mut errs, format!("triggers[{i}].filter"), f);
        }
        if let Trigger::Cron { schedule, .. } = t
            && let Err(e) = crate::schedule::parse_cron(schedule)
        {
            errs.push(format!("triggers[{i}].cron.schedule"), format!("invalid cron `{schedule}`: {e}"));
        }
    }
    if let Some(c) = &wf.concurrency {
        if c.max == 0 {
            errs.push("concurrency.max", "must be at least 1");
        }
        check_cel(&mut errs, "concurrency.key".into(), &c.key);
    }
    if let Some(s) = &wf.singleton {
        check_cel(&mut errs, "singleton.key".into(), &s.key);
    }
    if let Some(d) = &wf.debounce {
        check_cel(&mut errs, "debounce.key".into(), &d.key);
    }
    if let Some(d) = &wf.debounce {
        check_duration(&mut errs, "debounce.window".into(), &d.window);
    }

    // Ids are unique across both sections: outputs are addressed as
    // `steps.<id>` from either one.
    let mut seen = HashSet::new();
    for step in wf.all_steps() {
        if !seen.insert(step.id.as_str()) {
            errs.push(format!("steps[{}]", step.id), "duplicate step id");
        }
    }

    check_section(&mut errs, "steps", &wf.steps);
    check_section(&mut errs, "on_failure", &wf.on_failure);

    if errs.0.is_empty() { Ok(()) } else { Err(errs.0) }
}

/// Per-step checks plus the DAG within one section. `needs` never crosses
/// sections: `on_failure` steps run after the main DAG has stopped, so a
/// dependency on a main step would be meaningless (its output is still
/// readable as `steps.<id>`).
fn check_section(errs: &mut Errors, section: &str, steps: &[Step]) {
    let ids: HashMap<&str, usize> = steps.iter().enumerate().map(|(i, s)| (s.id.as_str(), i)).collect();
    let mut graph = DiGraphMap::<&str, ()>::new();

    for step in steps {
        let at = format!("{section}[{}]", step.id);
        if !is_ident(&step.id) {
            errs.push(&at, "id must match [a-z0-9][a-z0-9_-]*");
        }
        if !is_kind(&step.kind) {
            errs.push(
                format!("{at}.kind"),
                format!("`{}` is not a step kind (expected e.g. `shell.run`, `agent.run@1`, `sdk:worker/fn`)", step.kind),
            );
        }
        if let Some(t) = &step.timeout {
            check_duration(errs, format!("{at}.timeout"), t);
        }
        if let Some(r) = &step.retry {
            if r.max_attempts == 0 {
                errs.push(format!("{at}.retry.max_attempts"), "must be at least 1");
            }
            if let Some(b) = &r.backoff {
                check_duration(errs, format!("{at}.retry.backoff"), b);
            }
            if let Some(b) = &r.max_backoff {
                check_duration(errs, format!("{at}.retry.max_backoff"), b);
            }
        }

        if let Some(c) = &step.condition {
            check_cel(errs, format!("{at}.if"), c);
        }
        for (k, v) in &step.with {
            check_templates(errs, &format!("{at}.with.{k}"), v);
        }
        if let Some(lb) = &step.loop_back {
            if lb.max_iters == 0 {
                errs.push(format!("{at}.loop_back.max_iters"), "must be at least 1");
            }
            if let Some(w) = &lb.when {
                check_cel(errs, format!("{at}.loop_back.when"), w);
            }
            if !ancestors(steps, &step.id).contains(lb.to.as_str()) {
                errs.push(format!("{at}.loop_back.to"), format!("`{}` is not an ancestor of `{}`", lb.to, step.id));
            }
        }

        graph.add_node(step.id.as_str());
        let mut needs_seen = HashSet::new();
        for dep in &step.needs {
            if !needs_seen.insert(dep.as_str()) {
                errs.push(format!("{at}.needs"), format!("`{dep}` listed twice"));
            } else if dep == &step.id {
                errs.push(format!("{at}.needs"), "a step cannot need itself");
            } else if ids.contains_key(dep.as_str()) {
                graph.add_edge(dep.as_str(), step.id.as_str(), ());
            } else {
                errs.push(format!("{at}.needs"), format!("unknown step `{dep}` in {section}"));
            }
        }
    }

    if let Err(cycle) = toposort(&graph, None) {
        errs.push(section, format!("dependency cycle through step `{}`", cycle.node_id()));
    }
}

/// Every step `id` transitively needs (not including itself).
fn ancestors<'a>(steps: &'a [Step], id: &str) -> HashSet<&'a str> {
    let by_id: HashMap<&str, &Step> = steps.iter().map(|s| (s.id.as_str(), s)).collect();
    let mut out = HashSet::new();
    let mut stack: Vec<&str> = by_id.get(id).map(|s| s.needs.iter().map(String::as_str).collect()).unwrap_or_default();
    while let Some(cur) = stack.pop() {
        if let Some(s) = by_id.get(cur)
            && out.insert(s.id.as_str())
        {
            stack.extend(s.needs.iter().map(String::as_str));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn load(src: &str) -> Result<Workflow, Vec<String>> {
        Workflow::from_yaml(src).map_err(|e| match e {
            crate::LoadError::Invalid(v) => v.into_iter().map(|e| e.to_string()).collect(),
            other => vec![other.to_string()],
        })
    }

    #[test]
    fn minimal_workflow_is_valid() {
        let wf = load("name: hello\nsteps:\n  - id: say\n    kind: shell.run\n    with: {cmd: echo hi}\n").unwrap();
        assert_eq!(wf.steps[0].with["cmd"], "echo hi");
    }

    #[test]
    fn idents_and_kinds() {
        assert!(is_ident("flake-bump-fix") && is_ident("a1_b") && !is_ident("-x") && !is_ident("A") && !is_ident(""));
        for ok in ["shell.run", "agent.run@1", "forge.issue.create", "sdk:bump/fix"] {
            assert!(is_kind(ok), "{ok}");
        }
        for bad in ["", "Shell.run", "agent.run@", "agent.run@v1", "sdk:x", "a..b"] {
            assert!(!is_kind(bad), "{bad}");
        }
    }

    #[test]
    fn reports_every_problem() {
        let errs = load(
            r#"
name: Bad Name
concurrency: {key: "'x'", max: 0}
steps:
  - {id: a, kind: shell.run, needs: [a, ghost], timeout: soon}
  - {id: a, kind: "not a kind", retry: {max_attempts: 0}}
"#,
        )
        .unwrap_err();
        let joined = errs.join("\n");
        for want in [
            "name:",
            "concurrency.max",
            "duplicate step id",
            "cannot need itself",
            "unknown step `ghost`",
            "invalid duration `soon`",
            "is not a step kind",
            "retry.max_attempts",
        ] {
            assert!(joined.contains(want), "missing `{want}` in:\n{joined}");
        }
    }

    #[test]
    fn detects_cycles() {
        let errs = load(
            "name: c\nsteps:\n  - {id: a, kind: x.y, needs: [c]}\n  - {id: b, kind: x.y, needs: [a]}\n  - {id: c, kind: x.y, needs: [b]}\n",
        )
        .unwrap_err();
        assert!(errs.iter().any(|e| e.contains("dependency cycle")), "{errs:?}");
    }

    #[test]
    fn needs_do_not_cross_sections() {
        let errs = load(
            "name: s\nsteps:\n  - {id: a, kind: x.y}\non_failure:\n  - {id: n, kind: notify.ntfy, needs: [a]}\n",
        )
        .unwrap_err();
        assert!(errs.iter().any(|e| e.contains("unknown step `a` in on_failure")), "{errs:?}");
    }

    #[test]
    fn checks_expressions_and_loop_back() {
        let errs = load(
            r#"
name: e
triggers: [{cron: {schedule: "not cron"}}]
steps:
  - {id: a, kind: x.y, if: "input.n >", with: {p: "{{ broken"}}
  - {id: b, kind: x.y, needs: [a], loop_back: {to: c}}
  - {id: c, kind: x.y}
"#,
        )
        .unwrap_err()
        .join("\n");
        for want in ["invalid cron", "steps[a].if", "steps[a].with.p", "not an ancestor"] {
            assert!(errs.contains(want), "missing `{want}` in:\n{errs}");
        }
    }

    #[test]
    fn descendants_follow_needs() {
        let wf = load("name: d\nsteps:\n  - {id: a, kind: x.y}\n  - {id: b, kind: x.y, needs: [a]}\n  - {id: c, kind: x.y, needs: [b]}\n  - {id: z, kind: x.y}\n").unwrap();
        assert_eq!(wf.descendants("a"), ["a", "b", "c"]);
    }

    #[test]
    fn rejects_unknown_fields() {
        let errs = load("name: u\nsteps:\n  - {id: a, kind: x.y, neds: [b]}\n").unwrap_err();
        assert!(errs[0].contains("neds"), "{errs:?}");
    }

    #[test]
    fn bundled_examples_validate() {
        let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../../examples");
        let mut n = 0;
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().is_some_and(|e| e == "yaml") {
                let src = std::fs::read_to_string(&path).unwrap();
                load(&src).unwrap_or_else(|e| panic!("{}: {e:?}", path.display()));
                n += 1;
            }
        }
        assert!(n > 0, "no examples found in {dir}");
    }

    #[test]
    fn schema_mentions_steps() {
        let schema = Workflow::json_schema().to_string();
        assert!(schema.contains("\"steps\"") && schema.contains("\"needs\""));
    }
}
