# foreman

An agent-driven workflow engine: DAGs of shell, LLM, agent (Claude Code /
Codex), git/forge and wait steps, with light durable execution on
PostgreSQL. The design and the reasoning behind it are in
[DESIGN.md](DESIGN.md); this file is how to use and run it.

## Layout

| Crate | What |
|---|---|
| `foreman-core` | the workflow IR, YAML loader, validation, CEL + minijinja expressions, cron, the Rust builder |
| `foreman-store` | schema/migrations, rows, tokens |
| `foreman-engine` | triggers (dedup, singleton, concurrency, debounce), DAG advancement, retries, loop-backs, waits, cron |
| `foreman-worker` | claims tasks, runs step kinds in environments (host or rootless Podman), agent drivers |
| `foreman-sdk` | code-first workflows and step kinds in Rust |
| `foreman` | the binary: server (API, UI, OIDC, MCP, engine), worker, CLI |

## Durability, in one paragraph

Postgres is the only state. A run is a DAG of steps; a step that completes
stores its output and never runs again. Work is a queue of tasks claimed with
`FOR UPDATE SKIP LOCKED` under a lease the worker heartbeats; a dead worker's
lease expires and the task is retried. Workers only write an outcome onto
their task; the engine applies it (retry with backoff, loop-back, failure
handling, completion) in one transaction per run. Inside a step,
`checkpoint`s memoize sub-results, and waits (approval, event, sleep, child
run, SDK `ctx.sleep`/`wait_for_event`) release the worker slot. Agent steps
persist the CLI's session id as soon as it appears, so a retry or a
loop-back resumes the same session (`claude --resume`, `codex exec resume`).
There is no determinism requirement anywhere.

## Writing workflows

YAML (see `examples/`, and `foreman schema` for the JSON Schema):

```yaml
name: hello
triggers: [{manual: {}}, {cron: {schedule: "0 9 * * *"}}]
concurrency: {key: "input.repo", max: 1}
steps:
  - id: build
    kind: shell.run
    retry: {max_attempts: 3, backoff: 30s}
    timeout: 30m
    with: {cmd: "nix build .#{{ input.attr }}"}
  - id: tell
    kind: notify.ntfy
    needs: [build]
    if: "steps.build.output.exit_code == 0"
    with: {message: "built {{ input.attr }}"}
```

- `with:` strings are minijinja templates over `{input, steps, run, feedback,
  signals}`; a string that is exactly `{{ expr }}` keeps its JSON type.
- `if:` is CEL. A skipped step skips its dependents unless they have their
  own `if:` (that is how branches join).
- `loop_back: {to, max_iters, when}` re-enters an earlier step when this one
  fails (or `when` holds); the target sees this step's result as
  `feedback.<to>`.
- `on_failure:` steps run after the main DAG fails.

Step kinds: engine-local `noop`, `transform`, `wait.sleep`, `wait.approval`,
`wait.event`, `event.emit`, `workflow.spawn`, `kv.get`, `kv.set`; worker
`shell.run`, `http.request`, `notify.ntfy`, `llm.complete`, `llm.extract`,
`llm.classify`, `agent.run`, `git.checkout`, `git.commit_push`,
`forge.open_pr`, `forge.merge_pr`, `forge.comment`, `forge.issue`,
`forge.issue_find`, `forge.issue_list`, `forge.pr_list`, `nixcfg.wait`; and
`sdk:<worker>/<fn>` from SDK workers. Each kind's arguments are documented
at the top of its source file (`crates/foreman-worker/src/steps/*.rs`,
`crates/foreman-engine/src/advance.rs`).

Rust (same IR): see the `foreman-sdk` crate docs and `crates/foreman-sdk/tests/sdk.rs`.

## Auth

- **Humans** log in with OIDC (Authentik) and get roles from groups
  (`foreman_admins`, `foreman_operators`, optional viewers). Approvals, token
  management and other human-only actions need a login; no token reaches
  them. Approvals with `step_up: true` need a login from the last 10 minutes.
- **Automations** use API tokens with scopes, e.g.
  `workflow:flake-bump-fix:trigger`, `run:*:read`, `event:deploy:emit`
  (`*` globs within a segment; `admin` = everything). Create them in the UI
  (admins) or on the host: `sudo -u foreman foreman token create --name ci --scope workflow:flake-bump-fix:trigger`.
- Authentik **machine tokens** (client_credentials JWTs for the foreman
  client) are accepted too, mapped to roles by their groups.
- **Forges** trust foreman itself: with `issuer.enable`, foreman serves OIDC
  discovery + a JWKS and signs short-lived JWTs per step for connections
  with an `audience` (Forgejo Authorized Integrations, Generic JWT).
- **Webhooks**: `/hooks/<workflow>` with a per-workflow HMAC secret
  (Forgejo/Gitea or GitHub signatures); redeliveries are deduplicated.
- **Agents in runs** get a short-lived `run:<id>:agent` token for their run's
  MCP gateway (`/agent-mcp/<run>`): progress, run context, events, KV.

## Interfaces

- Web UI: `/` runs and workflows, `/runs/<id>` steps + live log,
  `/approvals`, `/tokens`.
- JSON API under `/api/v1` (workflows, trigger, runs, log, SSE `stream`,
  cancel, events, approvals, tokens).
- MCP for external agents at `/mcp` (bearer token): list/validate/register/
  trigger workflows, get/wait/log/cancel runs, emit events.
- CLI on the host: `foreman validate|register|trigger|runs|approvals|approve|token ...`.

## Testing

- `cargo test --workspace` with `FOREMAN_TEST_DATABASE_URL` pointing at a
  scratch PostgreSQL 18 (the suites create and drop their own databases);
  without it the database suites skip. `nix build .#foreman` runs all of
  them against a throwaway server in the check phase.
- `nix build .#foreman-test` is the VM test of the NixOS module (server +
  worker, rootless Podman, mock LLM/ntfy, webhooks, approvals, a worker
  restart mid-step).

## Deploying on romeo

`nixos/romeo/services/foreman.nix` enables it at `foreman.h.b.nel.family`
(LAN/tailnet only) with Authentik login (blueprint
`nixos/whiskey/services/authentik/blueprints/foreman.yaml`; `service_admins`
are admins, `foreman_operators` operators), the local ollama and the
cli-proxy-api connections, and registers
`nixos/romeo/services/foreman/workflows/`. Still to do, each needing a secret
only a human can create:

1. ~~SSO~~ (done).
2. ~~Forge~~ (done, no stored token): foreman is a JWT issuer
   (`issuer.enable`), and whiskey's `services.forgejo.provision` declares
   the `foreman` bot, its repository access and an Authorized Integration
   trusting `https://foreman.h.b.nel.family`. Both ends read issuer,
   audience, allowed workflows and repos from
   `nixos/romeo/services/foreman/forge.nix`; to let another workflow or
   repo use the forge, add it there. `forge-smoke` exercises it live in
   `foreman/sandbox`. `nix build .#foreman-forgejo-test` covers the whole
   chain (clone, push, PR, comment, and a rejected workflow).
3. **Agents**: an Anthropic API key (or a `claude setup-token` token with
   `env = "CLAUDE_CODE_OAUTH_TOKEN"`) and/or a Codex key, as connections.
4. **Notifications**: a dedicated ntfy topic (not the auto-update topic) as
   an `ntfy` connection and `notifyConnection`.

With 2 and 3 in place, register `examples/flake-bump-fix.yaml` (add it to
the romeo workflows directory) and add the `if: failure()` trigger step to
`.forgejo/workflows/update.yml` with a token scoped to
`workflow:flake-bump-fix:trigger`.
