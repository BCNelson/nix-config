//! The Rust front-end for workflows: builds the same IR the YAML loader does.
//!
//! ```
//! use foreman_core::Workflow;
//! let wf = Workflow::builder("nightly")
//!     .cron("0 3 * * *")
//!     .step("checkout", "git.checkout").with("repo", "o/r").done()
//!     .step("build", "shell.run").needs(&["checkout"]).with("cmd", "nix build").retry(2, "30s").done()
//!     .build()
//!     .unwrap();
//! assert_eq!(wf.steps.len(), 2);
//! ```

use serde_json::Value;

use crate::{Concurrency, ConcurrencyStrategy, Debounce, LoadError, LoopBack, Retry, Singleton, SingletonConflict, Step, Trigger, WebhookAuth, Workflow};

pub struct WorkflowBuilder {
    wf: Workflow,
    on_failure: bool,
}

pub struct StepBuilder {
    parent: WorkflowBuilder,
    step: Step,
}

impl Workflow {
    pub fn builder(name: &str) -> WorkflowBuilder {
        WorkflowBuilder {
            wf: Workflow {
                name: name.to_owned(),
                description: None,
                triggers: vec![],
                concurrency: None,
                singleton: None,
                debounce: None,
                environment: None,
                connections: vec![],
                inputs: None,
                steps: vec![],
                on_failure: vec![],
            },
            on_failure: false,
        }
    }
}

impl WorkflowBuilder {
    pub fn description(mut self, d: &str) -> Self {
        self.wf.description = Some(d.to_owned());
        self
    }
    pub fn manual(mut self) -> Self {
        self.wf.triggers.push(Trigger::Manual {});
        self
    }
    pub fn cron(mut self, schedule: &str) -> Self {
        self.wf.triggers.push(Trigger::Cron { schedule: schedule.to_owned(), timezone: None });
        self
    }
    pub fn webhook(mut self, auth: WebhookAuth, filter: Option<&str>) -> Self {
        self.wf.triggers.push(Trigger::Webhook { auth, filter: filter.map(str::to_owned) });
        self
    }
    pub fn concurrency(mut self, key: &str, max: u32, strategy: ConcurrencyStrategy) -> Self {
        self.wf.concurrency = Some(Concurrency { key: key.to_owned(), max, strategy });
        self
    }
    pub fn singleton(mut self, key: &str, on_conflict: SingletonConflict) -> Self {
        self.wf.singleton = Some(Singleton { key: key.to_owned(), on_conflict });
        self
    }
    pub fn debounce(mut self, key: &str, window: &str) -> Self {
        self.wf.debounce = Some(Debounce { key: key.to_owned(), window: window.to_owned() });
        self
    }
    pub fn environment(mut self, env: &str) -> Self {
        self.wf.environment = Some(env.to_owned());
        self
    }
    /// Steps added after this go to `on_failure`.
    pub fn on_failure(mut self) -> Self {
        self.on_failure = true;
        self
    }
    pub fn step(self, id: &str, kind: &str) -> StepBuilder {
        StepBuilder {
            parent: self,
            step: Step {
                id: id.to_owned(),
                kind: kind.to_owned(),
                needs: vec![],
                condition: None,
                with: Default::default(),
                retry: None,
                timeout: None,
                tag: None,
                loop_back: None,
            },
        }
    }
    /// Validate and return the IR.
    pub fn build(self) -> Result<Workflow, LoadError> {
        crate::validate(&self.wf).map_err(LoadError::Invalid)?;
        Ok(self.wf)
    }
}

impl StepBuilder {
    pub fn needs(mut self, ids: &[&str]) -> Self {
        self.step.needs.extend(ids.iter().map(|s| (*s).to_owned()));
        self
    }
    pub fn when(mut self, cel: &str) -> Self {
        self.step.condition = Some(cel.to_owned());
        self
    }
    pub fn with(mut self, key: &str, value: impl Into<Value>) -> Self {
        self.step.with.insert(key.to_owned(), value.into());
        self
    }
    pub fn retry(mut self, max_attempts: u32, backoff: &str) -> Self {
        self.step.retry = Some(Retry { max_attempts, backoff: Some(backoff.to_owned()), max_backoff: None });
        self
    }
    pub fn timeout(mut self, t: &str) -> Self {
        self.step.timeout = Some(t.to_owned());
        self
    }
    pub fn tag(mut self, t: &str) -> Self {
        self.step.tag = Some(t.to_owned());
        self
    }
    pub fn loop_back(mut self, to: &str, max_iters: u32, when: Option<&str>) -> Self {
        self.step.loop_back = Some(LoopBack { to: to.to_owned(), max_iters, when: when.map(str::to_owned) });
        self
    }
    pub fn done(mut self) -> WorkflowBuilder {
        if self.parent.on_failure {
            self.parent.wf.on_failure.push(self.step);
        } else {
            self.parent.wf.steps.push(self.step);
        }
        self.parent
    }
}

#[cfg(test)]
mod tests {
    use crate::Workflow;

    #[test]
    fn builder_matches_yaml() {
        let built = Workflow::builder("b")
            .step("a", "noop").done()
            .step("c", "shell.run").needs(&["a"]).with("cmd", "true").when("input.go").done()
            .build()
            .unwrap();
        let yaml = Workflow::from_yaml("name: b\nsteps:\n  - {id: a, kind: noop}\n  - {id: c, kind: shell.run, needs: [a], with: {cmd: \"true\"}, if: input.go}\n").unwrap();
        assert_eq!(built, yaml);
        assert!(Workflow::builder("x").step("a", "noop").needs(&["ghost"]).done().build().is_err());
    }
}
