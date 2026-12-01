//! Expressions: CEL for conditions (`if:`, filters, concurrency keys) and
//! minijinja for templated string values in `with:`.
//!
//! Both evaluate against the same JSON context:
//! `{ input, steps: { <id>: { status, output, error } }, run: { id, date, url }, feedback, event }`.

use std::sync::{Arc, LazyLock};

use cel::{Context, Env, Program};
use minijinja::{Environment, UndefinedBehavior};
use serde_json::Value;

static CEL_ENV: LazyLock<Arc<Env>> = LazyLock::new(|| Arc::new(Env::stdlib()));

#[derive(Debug, thiserror::Error)]
pub enum ExprError {
    #[error("CEL parse error in `{expr}`: {msg}")]
    CelParse { expr: String, msg: String },
    #[error("CEL evaluation error in `{expr}`: {msg}")]
    CelEval { expr: String, msg: String },
    #[error("template error: {0}")]
    Template(String),
}

pub fn compile_cel(expr: &str) -> Result<Program, ExprError> {
    CEL_ENV.compile(expr).map_err(|e| ExprError::CelParse { expr: expr.into(), msg: e.to_string() })
}

/// Evaluate a CEL expression against a JSON context object; each top-level
/// key becomes a variable.
pub fn eval_cel(expr: &str, ctx: &Value) -> Result<Value, ExprError> {
    let program = compile_cel(expr)?;
    let mut context = Context::with_env(CEL_ENV.clone());
    if let Value::Object(map) = ctx {
        for (k, v) in map {
            context
                .add_variable(k.clone(), v.clone())
                .map_err(|e| ExprError::CelEval { expr: expr.into(), msg: e.to_string() })?;
        }
    }
    let out = program
        .execute(&context)
        .map_err(|e| ExprError::CelEval { expr: expr.into(), msg: e.to_string() })?;
    out.json().map_err(|e| ExprError::CelEval { expr: expr.into(), msg: e.to_string() })
}

/// A condition: must evaluate to a bool.
pub fn eval_bool(expr: &str, ctx: &Value) -> Result<bool, ExprError> {
    match eval_cel(expr, ctx)? {
        Value::Bool(b) => Ok(b),
        other => Err(ExprError::CelEval { expr: expr.into(), msg: format!("expected a bool, got {other}") }),
    }
}

/// A key (concurrency, singleton, debounce): any scalar, stringified.
pub fn eval_key(expr: &str, ctx: &Value) -> Result<String, ExprError> {
    Ok(match eval_cel(expr, ctx)? {
        Value::String(s) => s,
        other => other.to_string(),
    })
}

fn jinja() -> Environment<'static> {
    let mut env = Environment::new();
    // A typo in a template should fail the step, not render an empty string
    // into a prompt or a shell command. SemiStrict still lets
    // `{% if feedback.fix %}` test for optional values.
    env.set_undefined_behavior(UndefinedBehavior::SemiStrict);
    env.set_fuel(Some(100_000));
    // Jinja2's truncate (minijinja core lacks it): cut to `length` chars,
    // ending in "...", for issue and PR titles.
    env.add_filter("truncate", |s: String, length: Option<usize>| -> String {
        let length = length.unwrap_or(255);
        if s.chars().count() <= length {
            return s;
        }
        let keep: String = s.chars().take(length.saturating_sub(3)).collect();
        format!("{}...", keep.trim_end())
    });
    env
}

static JINJA: LazyLock<Environment<'static>> = LazyLock::new(jinja);

pub fn render_str(template: &str, ctx: &Value) -> Result<String, ExprError> {
    if !template.contains("{{") && !template.contains("{%") {
        return Ok(template.to_owned());
    }
    JINJA
        .render_str(template, minijinja::Value::from(minijinja::value::Serde(ctx)))
        .map_err(|e| ExprError::Template(format!("{e:#}")))
}

/// Render every string inside a JSON value (recursively). A string that is
/// exactly one `{{ expr }}` keeps the expression's JSON type, so
/// `files: "{{ steps.fix.output.files }}"` stays a list.
pub fn render_value(v: &Value, ctx: &Value) -> Result<Value, ExprError> {
    Ok(match v {
        Value::String(s) => {
            let t = s.trim();
            if let Some(inner) = t.strip_prefix("{{").and_then(|r| r.strip_suffix("}}"))
                && !inner.contains("{{")
                && !inner.contains("}}")
            {
                let expr = JINJA.compile_expression(inner.trim()).map_err(|e| ExprError::Template(format!("{e:#}")))?;
                let out = expr.eval(minijinja::Value::from(minijinja::value::Serde(ctx))).map_err(|e| ExprError::Template(format!("{e:#}")))?;
                if out.is_undefined() {
                    return Err(ExprError::Template(format!("`{inner}` is undefined")));
                }
                serde_json::to_value(&out).map_err(|e| ExprError::Template(e.to_string()))?
            } else {
                Value::String(render_str(s, ctx)?)
            }
        }
        Value::Array(a) => Value::Array(a.iter().map(|x| render_value(x, ctx)).collect::<Result<_, _>>()?),
        Value::Object(m) => Value::Object(
            m.iter().map(|(k, x)| Ok((k.clone(), render_value(x, ctx)?))).collect::<Result<_, ExprError>>()?,
        ),
        other => other.clone(),
    })
}

/// Template syntax check without a context (for `validate`).
pub fn check_template(template: &str) -> Result<(), ExprError> {
    JINJA.template_from_str(template).map(|_| ()).map_err(|e| ExprError::Template(format!("{e:#}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn ctx() -> Value {
        json!({
            "input": {"n": 3, "hosts": ["a", "b"]},
            "steps": {
                "fix": {"status": "completed", "output": {"confidence": "high", "files": ["flake.lock", "overlays/bumps/x.nix"]}},
                "auto_merge": {"status": "skipped", "output": null}
            },
            "run": {"id": "r1", "date": "2026-11-28"}
        })
    }

    #[test]
    fn cel_conditions() {
        assert!(eval_bool("input.n > 2", &ctx()).unwrap());
        assert!(eval_bool("steps.auto_merge.status == 'skipped'", &ctx()).unwrap());
        assert!(eval_bool(
            "steps.fix.output.files.all(f, f == 'flake.lock' || f.startsWith('overlays/bumps/'))",
            &ctx()
        )
        .unwrap());
        assert!(eval_bool("input.n", &ctx()).is_err(), "non-bool must error");
        assert!(compile_cel("input.n >").is_err());
        assert_eq!(eval_key("'nix-config'", &ctx()).unwrap(), "nix-config");
        assert_eq!(eval_key("input.n", &ctx()).unwrap(), "3");
    }

    #[test]
    fn feedback_template_shapes() {
        let t = "{% if feedback.fix and feedback.fix.from == 'verify' %}tail={{ feedback.fix.error.data.tail }}{% elif feedback.fix %}note={{ feedback.fix.output.note }}{% else %}first{% endif %}";
        assert_eq!(render_str(t, &json!({"feedback": {}})).unwrap(), "first");
        let verify = json!({"feedback": {"fix": {"from": "verify", "output": null, "error": {"message": "x", "data": {"tail": "boom"}}}}});
        assert_eq!(render_str(t, &verify).unwrap(), "tail=boom");
        let approve = json!({"feedback": {"fix": {"from": "approve", "output": {"action": "revise", "note": "smaller"}, "error": null}}});
        assert_eq!(render_str(t, &approve).unwrap(), "note=smaller");
    }

    #[test]
    fn cel_guards_for_optional_and_skipped_values() {
        let ctx = json!({"input": {}, "steps": {"pr": {"status": "skipped", "output": null}}});
        assert!(!eval_bool("has(input.dry_run) && input.dry_run == true", &ctx).unwrap());
        assert!(eval_bool("!(has(input.dry_run) && input.dry_run == true)", &ctx).unwrap());
        // A guard on status keeps a skipped step's null output from erroring.
        assert!(!eval_bool("steps.pr.status == 'completed' && steps.pr.output.files.all(f, f == 'x')", &ctx).unwrap());
    }

    #[test]
    fn templates() {
        assert_eq!(render_str("hosts: {{ input.hosts | join(', ') }}", &ctx()).unwrap(), "hosts: a, b");
        assert_eq!(render_str("{{ 'abcdefghij' | truncate(6) }}", &ctx()).unwrap(), "abc...");
        assert_eq!(render_str("{{ 'short' | truncate(80) }}", &ctx()).unwrap(), "short");
        assert!(render_str("{{ input.missing }}", &ctx()).is_err(), "strict undefined");
        let v = render_value(&json!({"files": "{{ steps.fix.output.files }}", "n": "{{ input.n }}", "s": "x-{{ run.date }}"}), &ctx()).unwrap();
        assert_eq!(v, json!({"files": ["flake.lock", "overlays/bumps/x.nix"], "n": 3, "s": "x-2026-11-28"}));
        assert!(check_template("{{ a ").is_err());
        assert_eq!(render_str("{% if feedback %}x{% else %}none{% endif %}", &ctx()).unwrap(), "none");
    }
}
