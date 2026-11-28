# Agent automation engine — architecture plan

Name: **`foreman`**. Lives at `pkgs/foreman/`. This file is the approved architecture plan; examples/ holds the workflows in their current IR form (kind-specific config such as `cases` lives under `with:`, and branches are `if:` steps).

## Context
A self-hosted automation engine in Rust, modeled on Hatchet, whose main workers are AI agents
(sandboxed containers running `claude -p` / `codex`), with pluggable LLM providers, Authentik
SSO, and *light* durable execution: memoized steps in Postgres, no deterministic replay
(Temporal/DBOS-style is explicitly out). The goal is to run things like "on PR push, run a review
agent", "nightly, have an agent bump packages and open a PR", or "on alert, have an agent
investigate and post findings", all observable and approvable from a web UI.

## What we take from prior art
| Source | Take | Leave |
|---|---|---|
| **Hatchet** | engine / API / worker split; worker *slots* + heartbeat leases (4s/30s); CEL-keyed concurrency (`GROUP_ROUND_ROBIN`, `CANCEL_IN_PROGRESS`), dynamic rate limits; free the slot during long waits; sleep-OR-event conditions | gRPC bidi stream, RabbitMQ, replay-the-code durable tasks |
| **Absurd** (Ronacher) | the closest match to "light durable": state machine in SQL, pull workers, named + auto-numbered checkpoints (`iteration`, `iteration#2`), cached events (no wait/emit race), dedup-keyed crons, no determinism rule outside steps | no partitioning, so plan time partitions from day one |
| **Inngest** | `step.run(id)` memoization; flow-control vocabulary: debounce, singleton, throttle, cancel-on-event | HTTP push per step |
| **Windmill** | `SKIP LOCKED` pull queue; tag-routed worker groups (trust zones); approval resume URLs that carry a form payload; typed resources | the script-platform breadth; a JSON flow DSL as the only authoring surface |
| **Trigger.dev** | one *waitpoint token* primitive for approvals, webhooks, children and sleep | CRIU container checkpointing |
| **Restate / Cloudflare Agents** | an agent session as a *keyed actor*: one exclusive runner per session key, inputs queued | running a separate log/consensus server |
| **OpenHands V1 / Managed Agents** | control plane outside, agent loop inside the box, per-session key; the session is the unit of work | |
| **Copilot agent / container-use** | the result is a git branch or draft PR; egress allowlist by default; setup-steps hook | |
| **n8n / Windmill AI** | per-tool approval gates; a denial is returned to the model as the tool result | |

## Architecture

```
            Authentik (OIDC)                 Forgejo / GitHub webhooks, cron, MCP clients
                  │                                        │
         ┌────────▼────────────────────────────────────────▼───────┐
         │ foreman serve   (one binary, roles enabled by flags)      │
         │  api:    axum REST + SSE, OIDC login, rmcp MCP server   │
         │  engine: scheduler · timers/cron · waitpoint resolver   │
         │          · flow control · retention                     │
         └───────────────┬──────────────────────────────▲──────────┘
                         │ Postgres (sqlx): queue, state, events, checkpoints
         ┌───────────────▼──────────────────────────────┴──────────┐
         │ foreman worker  (pulls by tag; N slots; heartbeats)       │
         │   Sandbox trait ─► Podman (bollard) │ systemd-run │ μVM │
         │   Step kinds: agent · llm · shell · http · wait · sub   │
         └───────────────┬─────────────────────────────────────────┘
                         │ container: claude -p / codex app-server
                         │ + foreman-mcp sidecar tools (progress, approve,
                         │   checkpoint, artifact, spawn child)
```

### Cargo workspace: `pkgs/foreman/crates/*` (same pattern as `pkgs/spool/`)
- `foreman-core`: workflow model, DSL (serde + schemars JSON Schema), CEL (`cel`), templating (`minijinja`), `jaq` transforms, DAG validation (`petgraph`)
- `foreman-store`: sqlx + migrations; every queue and state transition is a SQL function or a tight CTE
- `foreman-engine`: scheduler, cron (`croner` + `next_fire_at` rows), waitpoints, flow control, leader election (`pg_try_advisory_lock`)
- `foreman-api`: axum, `openidconnect`, `tower-sessions` with the sqlx store, `utoipa` OpenAPI, SSE, `rmcp` streamable-HTTP server
- `foreman-steps`: built-in `StepKind` impls (see "Built-in step library")
- `foreman-worker`: claim loop, `Sandbox` trait, agent drivers, `genai` for LLM steps
- `foreman-sdk`: Rust workflow and durable-task API (`ctx.step`, `ctx.sleep`, `ctx.wait_for`, `ctx.spawn`) for code-defined workflows
- `foreman` (bin): `serve | worker | cli` subcommands, mirroring nixcfg-mcp's one-binary CLI+server shape
- `ui/`: SvelteKit (adapter-static) + Svelte Flow DAG view, embedded with `rust-embed`, TS types generated from the OpenAPI spec

### Data model (Postgres 18 on romeo)
- `workflows(id, name, version, spec jsonb, source)`: versioned; a run pins its version
- `runs(id, workflow_version, input, status, concurrency_key, dedup_key, parent_run, trigger)`
- `steps(run_id, step_id, status, attempt, output jsonb, error)`: DAG node state; ready = every `needs` is completed or skipped, recomputed in SQL when a step completes
- `tasks(id, step ref, tag, priority, available_at, lease_owner, lease_expires_at, slot)`: the queue; claim with `FOR UPDATE SKIP LOCKED`, wake with `LISTEN/NOTIFY`, reclaim on lease expiry
- `checkpoints(run_id, step_id, name, seq, value jsonb)`: memoized sub-steps (Absurd-style auto-numbering)
- `waitpoints(id, run_id, kind{approval,event,sleep,child,token}, filter cel, timeout_at, resolved_with jsonb)`: a waiting step releases its slot
- `events(id, key, payload, ts)`: cached, so a late waiter still matches
- `agent_sessions(key, provider, session_id, transcript bytea|path, workspace_ref, lock_owner)`: the keyed actor; one runner per key, extra inputs queued
- `run_log(run_id, step_id, ts, kind, data jsonb)`: NDJSON stream from agents; **time-partitioned**, with retention
- `schedules`, `triggers`, `providers`, `rate_limits` (token bucket rows), `artifacts`
- `principals`, `api_tokens(hash, principal, scopes, expires_at, cidrs, last_used)`, `connections`, `audit_log`
- `tools`, `mcp_servers`, `toolsets`, `environments`, `env_snapshots(key, image, created_at)`

### Durable execution semantics (intentionally light)
- The unit of durability is the **step**. Its output is persisted; a completed step never re-runs.
- Inside a step, `checkpoint(name)` memoizes sub-results. There is no rule that code be deterministic: code between checkpoints just re-runs on retry.
- Delivery is at least once. Retries use backoff and `max_attempts`. Timeouts are per attempt and per step.
- **Agent steps are resumable rather than replayed.** After `system/init` (claude) or `thread.started` (codex), the session id goes into `agent_sessions`. The transcript and workspace branch are persisted when the step ends and periodically while it runs. A retry starts a fresh container, restores the workspace, and runs `--resume <id>` / `thread/resume` with "continue". SIGINT comes before SIGTERM, so the turn is recorded.

### Agent drivers
- **Claude Code:** `claude -p --output-format stream-json --verbose --permission-mode <x> --mcp-config foreman.json --max-budget-usd N [--json-schema]`. Use `--bare` with API-key auth so untrusted repo hooks and `.mcp.json` never run. Parse `system/init`, `assistant`, `stream_event`, `result` (cost, structured_output). Route approvals through `--permission-prompt-tool mcp__foreman__approve`.
- **Codex:** `codex app-server` (JSON-RPC over stdio). `item/*/requestApproval` maps onto foreman approval waitpoints; `turn/interrupt` handles cancel. Fall back to `codex exec --json` plus `exec resume` for simple runs.
- **Generic:** any CLI that emits JSONL. Use this for opencode, pi and goose later.
- An in-container **foreman MCP server** (per-run JWT, scoped with biscuit later) gives the agent `report_progress`, `request_approval`, `checkpoint`, `put_artifact`, `spawn_workflow` and `emit_event`. Any foreman workflow can also be exposed to agents as a tool (Kestra's flows-as-tools).

### Sandboxes
- `Sandbox` trait: `prepare(workspace) → start(spec) → stream logs → wait → snapshot → destroy`.
- v1: **rootless Podman via `bollard`** under a dedicated `foreman` user, with linger, like `forgejo-runner.nix`. Images are built with Nix `dockerTools.streamLayeredImage` (claude-code, codex, git, nix, jq). Per-run memory and CPU limits; a network allowlist comes later (egress proxy).
- Workspace = git clone into a volume. The result is a pushed branch or PR on Forgejo, which is also the snapshot to resume from.
- Later: a `systemd-run` transient-unit backend (zbus), then microVMs (microvm.nix/cloud-hypervisor) for untrusted repos.

### LLM providers
- A `providers` registry: anthropic, openai, gemini, ollama (romeo), openrouter, and OpenAI-compatible endpoints such as `cli-proxy-api` at `127.0.0.1:8317`.
- `llm` steps call providers in-process with **`genai`** (native protocols, streaming, tool calls) and support `output_schema`.
- Agent steps get provider credentials injected as env (`ANTHROPIC_API_KEY`, `ANTHROPIC_BASE_URL`, `CODEX_API_KEY`, `OPENAI_BASE_URL`). This is how an agent is pointed at ollama or a gateway.
- **Two credential modes per provider (decided: both).**
  - `api_key` mode (default): Claude runs with `--bare`, so repo hooks, plugins, CLAUDE.md and `.mcp.json` are ignored.
  - `subscription` mode: `CLAUDE_CODE_OAUTH_TOKEN` from `claude setup-token`, or a codex `auth.json` mounted read-only from tmpfs.
    - `--bare` can't read the OAuth token, so the driver gets the same isolation by hand: an empty `HOME`, `--strict-mcp-config --mcp-config foreman.json`, `--settings` with hooks disabled, and `--setting-sources` limited so project settings aren't read.
    - The VM test asserts that a planted repo hook does **not** run.
    - Per-provider concurrency defaults to 1–2 in this mode, to stay within subscription limits.
  - The UI labels which mode a run used. The terms of service for automated subscription use are your call; this is personal, single-user use.
- Per-provider rate limits (Hatchet-style dynamic keys) and cost accounting from `result.total_cost_usd` and token usage, with per-workflow budgets.
- An optional LiteLLM gateway later, if central keys and budgets across tools become worth it.

### Workflow definition: two front-ends, one IR (decided: both from day one)
- Both front-ends compile to the same **workflow IR** (`foreman-core::Spec`). The engine only sees IR, so the second front-end costs a parser or registration path, not a second engine.
- **YAML DSL** in git (a `workflows/` dir synced from a repo) and editable in the UI. Steps have `id, kind, needs, if (CEL), with (minijinja), retry, timeout, concurrency, sandbox, approval`. Flow-level settings are `concurrency {key, max, strategy}`, `debounce`, `singleton`, `cancel_on` and `triggers`. A JSON Schema (schemars) gives editor completion and lets agents validate workflows through MCP.
- **Rust SDK (`foreman-sdk`)**, Hatchet-style. A worker binary registers workflows at connect time, and each registers as an IR version with `source = worker:<name>`.
  - DAG form: `Workflow::new("x").step("a", |ctx| ...).step("b").needs(["a"])`.
  - Durable-task form: one step whose body uses `ctx.checkpoint(name, fut)`, `ctx.sleep(d)`, `ctx.wait_for(event, cel, timeout)`, `ctx.spawn(workflow, input)`, `ctx.agent(spec)`.
  - Waits are checkpoints. On resume the body re-runs, and completed checkpoints return their stored values (Absurd semantics). Code between checkpoints just re-runs; no determinism lint.
  - YAML steps can call SDK-registered step kinds (`kind: sdk:<worker>/<fn>`), and SDK code can spawn YAML workflows.
- Worker protocol (shared by both): HTTP long-poll claim plus a WebSocket for heartbeats and log push, with versioned JSON messages. No gRPC; it stays curl-able and works behind nginx.

### Auth / SSO: humans log in, automations use tokens
A single **principal + scope** model sits behind every entry point (UI, REST, webhooks, MCP, workers, in-run agents). A principal is a human, a service account, a worker or a run. Each route declares the scope it needs, so "some areas need a human login" and "some areas accept tokens" is a property of the route, not a separate auth stack.

**Humans (interactive areas):**
- OIDC auth-code + PKCE against `auth.nel.family` (`openidconnect`), with sessions in Postgres (`tower-sessions` with the sqlx store). Blueprint `nixos/whiskey/services/authentik/blueprints/foreman.yaml`, copied from `grafana.yaml` (explicit `grant_types: [authorization_code, refresh_token]`).
- Authentik groups map to roles: `foreman_admin`, `foreman_operator` (run/approve), `foreman_viewer`.
- Some areas are **human-only**, meaning no token can reach them: secret and provider-credential management, creating and revoking tokens, approving a gated step, and role changes. Approvals can also require a fresh login (`max_age` / step-up) before resolving.

**Automations (token areas):** three token kinds, all validated by the same middleware.
1. **Foreman API tokens** (service accounts). Created in the UI by a human. Opaque `foreman_pat_…` strings, stored hashed (argon2/sha256), with fine-grained scopes and optional expiry and IP/CIDR allowlists, plus `last_used` tracking and revocation. Scopes look like `workflow:<name|glob>:trigger`, `run:read`, `run:cancel`, `event:emit:<key glob>`, `approval:resolve:<workflow>`. Examples: a Forgejo CI job, a Home Assistant automation, a cron on another host, or your own agents through MCP.
2. **Authentik machine tokens.** Accept JWT access tokens that Authentik issues to service accounts via `client_credentials` (validated against the provider's JWKS with `jsonwebtoken`, checking `aud`/`iss`). Authentik groups on the service account map to foreman scopes. Other services already registered in Authentik can then call foreman with no foreman-specific secret. A Nix-declared token (agenix) works for infrastructure callers.
3. **Webhook triggers.** A per-trigger URL with an HMAC secret (Forgejo/GitHub signature formats), or a per-trigger bearer token. Each is scoped to exactly one workflow. CEL filters decide which events start a run.

**Run-scoped tokens (inside the sandbox):** each run gets a short-lived JWT tied to its `run_id`. It can only talk to that run's foreman MCP tools (progress, checkpoint, request approval) and spawn workflows on an allowlist the workflow declares. It expires when the run ends. A biscuit upgrade later would let a run attenuate it further for child runs.

**Outbound credentials (automations calling other services):**
- **Connections** are typed credential records for Forgejo, Grafana, Home Assistant, OpenBao, ntfy and LLM providers. They're human-managed and referenced by name in workflows (`uses: connection/forgejo-bot`).
- Kinds: a static token, an OAuth2 client-credentials token minted from Authentik and refreshed automatically, an OpenBao dynamic secret, or a subscription credential.
- They're injected into the sandbox only for steps that declare them, and masked in logs.

**Audit:** every trigger, approval and token use is written to `audit_log(principal, scope, action, target, ts, ip)` and shown in the UI. A run records who or what started it.

Workers use a static agenix enrolment token and are scoped to claiming tasks for their tags.

### Secrets
- foreman's own secrets (OIDC client secret, worker token, provider keys) via agenix, following the opengym pattern.
- Per-workflow secrets by reference (`secret://openbao/kv/path#key`) resolved at dispatch with `vaultrs`, injected as env or tmpfs files, and masked in logs. Never stored in step outputs.

### Triggers, notifications and observability
- Triggers: manual (UI/CLI/MCP), cron, Forgejo/GitHub webhooks (HMAC), a generic event POST, child runs.
- Notifications: ntfy and Matrix on failure or pending approval; approval links carry a form payload.
- Observability: `tracing` + OTLP to the Grafana stack on whiskey; `traceparent` passed into containers; Prometheus metrics (queue depth, slot usage, cost); `services.bcnelson.checks.foreman`.

## Built-in step library (SDK + YAML + MCP)

**One implementation, three surfaces.** Every built-in is a Rust `StepKind` trait impl in `foreman-steps`, with typed `Input`/`Output` (serde + schemars), a declared retry/idempotency class, and the connections and scopes it needs. The same impl appears as:
- a YAML `kind: forge.open_pr`
- an SDK call `ctx.forge().open_pr(..)`
- optionally an MCP tool inside agent sandboxes (agents get `notify`, `ha.state`, etc. without their own credentials)

Each kind declares an idempotency class: `pure`, `idempotent` (keyed by run+step), or `effect` (never auto-retried after the side effect without an idempotency key). The engine uses it to decide what is safe to retry.

Priority tags: **P0** = M1–M2, **P1** = M3–M4, **P2** = later.

### 1. Durable control flow (the core primitives)
| Step | What | Pri |
|---|---|---|
| `checkpoint(name, fut)` | memoize a sub-result; auto-numbered in loops | P0 |
| `sleep(d)` / `sleep_until(t)` | timer waitpoint; frees the slot | P0 |
| `wait_for_event(key, cel, timeout)` | matches cached events, so there's no emit/wait race | P1 |
| `wait_for_approval(form_schema, approvers, timeout)` | resume link plus ntfy/Matrix; returns form data; step-up login | P1 |
| `wait_any([...])` / `wait_all` | race "approval vs 24h timeout", "event vs sleep" | P1 |
| `spawn(workflow, input)` / `spawn_and_wait` | child runs, pinned version; parent cancel cascades | P0 |
| `map(items, step, concurrency, fail_policy)` | fan-out with per-item retry (pgflow-style); reduce afterwards | P0 |
| `loop_until(cel, max_iters)` | bounded iteration, e.g. agent → test → feed back | P1 |
| `switch` / `if` (CEL) | branching; skipped steps count as satisfied for `needs` | P0 |
| `on_failure` / `finally` handlers | compensation (close PR, notify, release lock) | P1 |
| `lock(key)` / `singleton` / `debounce(key, d)` | "only one bump-agent per repo", "coalesce pushes for 2m" | P1 |
| `signal(run, payload)` | send input to a running or waiting run or agent session | P1 |

### 2. Agent steps (the containers)
| Step | What | Pri |
|---|---|---|
| `agent.run{driver: claude\|codex\|generic, prompt, workspace, output_schema, permission_mode, budget, tools, connections}` | run to completion; resumable via session id | P0 |
| `agent.continue(session_key, message)` | follow-up turn on an existing session (keyed actor) | P1 |
| `agent.ask_human(question)` | the agent pauses, the question goes to UI/ntfy, the answer is fed back (elicitation) | P1 |
| `agent.review(target, rubric)` | critic pass whose output schema is `{verdict, issues[]}`; pairs with `loop_until` | P1 |
| `agent.best_of_n(n, judge)` | N parallel attempts, then an LLM or test judge picks the winner | P2 |
| `agent.interactive` | park the session and print `claude --resume <id>` so you can take over locally | P2 |

### 3. Direct LLM steps (in-process via genai, no container)
| Step | What | Pri |
|---|---|---|
| `llm.complete(model, prompt, system)` | plain completion, streamed to the run log | P0 |
| `llm.extract(schema)` | structured JSON output, validated, with retry on schema failure | P0 |
| `llm.classify(labels)` | route a workflow (`switch` on the result); a cheap local model via ollama | P0 |
| `llm.tool_loop(tools, max_turns)` | lightweight agent with foreman steps as tools, for tasks that need no sandbox | P1 |
| `llm.embed` + `vector.search` | pgvector on the same Postgres (tendant already uses it) | P2 |
| `llm.judge(rubric)` | scoring for evals and `best_of_n` | P2 |

All of them take `provider` (with fallback chains, e.g. `ollama/qwen3 → anthropic/haiku`), share the rate limits and cost accounting, and can cache by prompt hash.

### 4. Code and repo
| Step | What | Pri |
|---|---|---|
| `git.checkout(repo, ref)` → workspace volume | uses a Forgejo connection | P0 |
| `git.commit_push(branch, message)` | the agent's work becomes a branch | P0 |
| `forge.open_pr` / `forge.comment` / `forge.status_comment` | living, updatable progress comment (claude-code-action style) | P0 |
| `forge.issue.create/label/close`, `forge.review` | Forgejo first, GitHub via the same trait | P1 |
| `shell.run(image, cmd)` | arbitrary command in the sandbox; JUnit/TAP output parsed into step output | P0 |
| `nix.build` / `nix.eval` / `nix.flake_update` | sandboxed; results and logs as artifacts | P1 |
| `diff.artifact` | captures the workspace diff for UI review before push | P1 |

### 5. Homelab integrations (connections-backed)
| Step | What | Pri |
|---|---|---|
| `http.request` | auth from a connection; retries keyed by idempotency key | P0 |
| `notify.ntfy` / `notify.matrix` / `notify.email` | including actionable approve/deny buttons | P0 |
| `ha.call_service` / `ha.state` / `ha.wait_for_state` | Home Assistant; the wait is a durable poll or a websocket subscription | P1 |
| `grafana.query` (PromQL/LogQL) / `grafana.annotate` | for "alert → investigate" workflows | P1 |
| `ssh.exec(host, cmd)` | through `.agents/hosts.json`, with an allowlist of hosts and commands per workflow | P1 |
| `nixcfg.wait(sha, until)` / `nixcfg.status` | "after deploy goes live, run smoke checks" | P1 |
| `openbao.read` / dynamic creds | short-lived credentials per run | P2 |
| `mcp.call(server, tool, args)` | call any MCP server (rmcp client), including the mcpproxy gateway | P1 |

### 6. Data and state
| Step | What | Pri |
|---|---|---|
| `transform(jaq)` / `template(minijinja)` / `validate(json_schema)` | pure; no worker slot (run in the engine) | P0 |
| `kv.get/set/cas(namespace, key)` | durable per-workflow state ("last processed id", "seen PRs") | P0 |
| `poll(source, cursor, interval)` | polling trigger with a stored cursor and dedupe (RSS, APIs without webhooks) | P1 |
| `artifact.put/get` | files, reports and diffs, linked in the UI | P1 |
| `cache(key, ttl, fut)` | cross-run memoization (unlike checkpoint, which is per run) | P2 |

### 7. Observability and guardrails (callable from any step)
`ctx.progress(pct, msg)`, `ctx.log`, `ctx.metric`, `ctx.annotate` (mirrored to Grafana), `budget.guard(max_usd)`, `ctx.cancelled()`. The run timeline shows each of these.

### SDK ergonomics
- A `#[foreman::workflow]` / `#[foreman::step]` macro over async fns with typed I/O. JSON Schemas are generated so the UI renders input forms and YAML can call SDK steps.
- `ctx.connection::<Forgejo>("forgejo-bot")` hands out typed clients. Secrets never touch step outputs.
- **Testing harness `foreman_sdk::testing`**: a fake clock (sleeps resolve instantly), injectable events and approvals, and **recorded agent replays**, meaning a captured stream-json transcript replays as a fake `agent.run`. Workflows get golden tests in `cargo test` without spending tokens.
- Each step kind is versioned (`forge.open_pr@1`), so YAML pins stay stable across foreman upgrades.

### Example workflows this enables (acceptance targets)
1. **PR review:** a Forgejo webhook triggers `git.checkout`, then `agent.run(review, output_schema)`, then `forge.status_comment`. Pushes to the same PR are debounced for 2 minutes and singleton per PR.
2. **Nightly bump:** a cron runs `map(packages)`, then `agent.run(bump-package skill)`, then `shell.run(nix build)`, then `loop_until(green, 3)`, then `forge.open_pr`, then `notify`.
3. **Alert triage:** a Grafana webhook triggers `grafana.query` and `ssh.exec(journalctl)`, then `llm.classify`, then a `switch` between an agent investigation and `notify`. `wait_for_approval` gates any remediation.
4. **Deploy smoke:** `nixcfg.wait(sha, live)`, then `http.request` checks, then `agent.run` if they fail.
5. **Home:** `ha.wait_for_state`, then `llm.complete` to summarize, then `notify.matrix`.

## Agent capabilities: tools, MCP servers, environments

The guiding rule is that **credentials and policy live in foreman, outside the sandbox**. The agent sees exactly one MCP endpoint, its run's foreman gateway, plus whatever binaries its environment ships. Everything is declared per workflow or step as a **toolset** and resolved at dispatch.

```
 sandbox (podman)                         foreman (outside)
 ┌──────────────────────────┐             ┌───────────────────────────────────┐
 │ claude -p / codex        │  run JWT    │ /mcp/run/<run_id>  (rmcp gateway) │
 │   mcp: foreman ────────────┼────────────►│  ├ foreman tools (progress, approve)│
 │   mcp: local stdio srvs  │             │  ├ custom tools (SDK/YAML/workflow)│
 │ env: nix devShell, repo  │             │  ├ proxied upstream MCP servers   │
 └──────────────────────────┘             │  │   (+ creds from connections)   │
                                          │  └ policy: allowlist · approval · │
                                          │     rate limit · audit · redaction│
                                          └───────────────────────────────────┘
```

### A. Custom tools (written by you, given to agents)
A **tool** is a named, schema'd callable with a policy. There are four ways to write one, and all of them register into the same tool registry (`tools(name, version, input_schema, output_schema, impl, policy)`):
1. **Rust SDK:** `#[foreman::tool(description = "...")] async fn deploy_status(ctx, Input) -> Result<Output>`. It's compiled into a worker binary and registered when the worker connects; the engine routes calls to a worker carrying that tool's tag. Use this for real logic with typed clients (`ctx.connection::<Forgejo>()`).
2. **Step-backed (YAML):** expose any built-in step kind as a tool with fixed and templated args, e.g. `tool: {name: notify_me, step: notify.ntfy, with: {topic: agents}, expose: [message]}`. No code needed.
3. **Workflow-backed:** any workflow can be a tool (Kestra's flows-as-tools). The call becomes a child run (`spawn_and_wait`), with full durability, retries and its own approvals. Use this for long or composite tools ("run the full test matrix").
4. **Script tools:** a small script that runs inside the sandbox (bash/python/nushell) and is declared in the environment. It's surfaced as a native CLI on PATH rather than over MCP, because agents are good at CLIs and this needs no network round trip.

Every tool carries a policy:
- `approval: never | always | cel("input.branch == 'main'")`
- `idempotency` class (from the step library)
- `rate_limit`, `timeout`, `scopes_required`
- `redact` (output fields to mask)

A denied approval returns to the model as the tool result ("denied by Bradley: <reason>"), so the agent adapts instead of crashing (n8n pattern). Tool calls are logged as `run_log` entries and get timeline events in the UI.

**Tool dev loop:** `foreman tool test <name> --input '{...}'` runs a tool outside any agent. `foreman tool schema` prints what the model will see. Recorded agent replays (testing harness) cover tool use in golden tests.

### B. MCP servers (third-party or your own)
An `mcp_servers` registry records name, transport, connection and default tool filter.
- **Remote HTTP servers** (Grafana MCP on whiskey, Home Assistant, Forgejo, the mcpproxy gateway, SaaS servers): **proxied** through the run's foreman gateway using the rmcp client plus the server's rmcp server.
  - Auth comes from a connection: a static bearer, OAuth via rmcp's `auth` feature (tokens refreshed and stored by foreman), or Authentik client-credentials.
  - The token never enters the container. Foreman injects it on the upstream hop.
  - Tools are namespaced (`grafana__query_prometheus`) and filtered by allow/deny globs per toolset. Each tool can get an approval policy just like a custom tool (e.g. `ha__call_service` → `approval: always`).
- **Stdio servers** (nixcfg-mcp, ssh-mcp, any npx/uvx server): two modes.
  - *In-sandbox*: the package comes from the environment (Nix), and foreman writes it into the agent's MCP config. Use this for servers that need the workspace (language servers, filesystem). It gets only the credentials the toolset grants it.
  - *Host-side*: foreman runs it as a long-lived child process (rmcp `transport-child-process`) under a hardened systemd unit and proxies it like a remote server. Use this for servers that hold credentials or reach the network (ssh-mcp, nixcfg-mcp).
- **Config generation:** for Claude, foreman writes `foreman-mcp.json` and runs with `--strict-mcp-config --mcp-config`. For Codex, it writes `mcp_servers` into a run-local `CODEX_HOME/config.toml`. The agent always sees the same logical toolset whichever driver runs it.
- **Health:** foreman checks `system/init.mcp_servers[].status` and `mcp_server_errors`. It fails fast (or warns, per policy) when a required server didn't connect, rather than letting the agent flail.
- **Importing:** `foreman mcp import` reads an existing `.mcp.json` / `programs.mcp.servers` definition, so the home-manager MCP registry can be reused instead of re-declared.

### C. Development environments for agents
An **environment** is a named, reproducible sandbox spec: what the agent has on PATH, which services run beside it, how the repo is prepared, and what the network can reach. It's defined in three layers, each optional:
1. **Base images**, declared in Nix in this repo (`foreman.environments.<name>` in the module).
   - Built with `dockerTools.streamLayeredImage` from a package list: claude-code, codex, git, nix, jq, ripgrep, language toolchains, script tools, in-sandbox MCP servers.
   - Updated with the daily flake bump, like everything else. Images are content-addressed, so a run records exactly which one it used.
   - Starting set: `base` (git + agents + nix), `rust`, `node`, `python`, `nix-config` (this repo's dev shell, for agents working on the flake itself).
2. **Repo-provided environment**, detected in the workspace and evaluated *inside the sandbox*, never on the host.
   - Detected files: `flake.nix` devShell, `devenv.nix`, `.foreman/environment.yaml`, `copilot-setup-steps`-style `setup:` commands.
   - Foreman runs `nix develop --command` / `devenv shell` as the agent's process wrapper.
   - This is what makes it work for arbitrary repos without a per-repo image.
3. **Workflow overrides:** extra packages, env vars, `setup:` steps, resource limits and network policy per step.

Performance and caching:
- **Shared Nix store cache**: a per-environment persistent `/nix` volume, or the host store mounted read-only plus a writable overlay, along with the repo's binary caches (romeo, cache.nixos.org). The first `nix develop` is slow; later ones are near-instant.
- **Prepared-environment snapshots**: after `setup:` succeeds, the container is committed as an image keyed by `(env, repo, hash(flake.lock / lockfiles))`. The next run with the same key skips setup (Modal/E2B filesystem-snapshot idea, without memory snapshots).
- **Warm pool** (P2): keep N prepared containers per hot environment for instant starts.
- Persistent per-repo caches for `cargo`/`npm`/`uv`, mounted read-write and keyed by repo.

Services and network:
- **Service sidecars**: `services: [postgres:18, redis]` run in the same Podman pod and are reachable on localhost. They're torn down with the run, so tests that need a database work.
- **Network policy**:
  - `none`, then `allowlist` (the default: the LLM provider, foreman, Forgejo and Nix caches, through an egress proxy that enforces and logs hostnames), then `open`.
  - In subscription mode the allowlist must include the provider's auth endpoints.
- **Agent context injection**: foreman drops in `AGENTS.md`/`CLAUDE.md` additions, skills (`.claude/skills`, codex skills), subagent definitions and settings per workflow. Packaging the skills already in `.agents/skills/` into the `nix-config` environment lets an agent follow the same deploy rules you do.
- **Limits**: CPU, memory, pids and disk quota per run, and wall-clock timeout. All runs go in a `foreman.slice` (a lowprio-style slice, like the CI cap on romeo).

Lifecycle: `prepare` (pull or build the image, restore the snapshot, clone, set up) → `run agent` → `collect` (diff, artifacts, push branch) → `snapshot?` (on pause or approval, so resume restores the files) → `destroy`.

### Milestone placement
- **M2:** base images (Nix), git workspace, in-sandbox stdio MCP, the foreman gateway with foreman tools, SDK `#[foreman::tool]`, step-backed tools.
- **M3:** proxied remote MCP with connection auth, tool approval policies, workflow-backed tools, repo `flake.nix`/devenv detection, the shared Nix store cache.
- **M5:** prepared-env snapshots, warm pool, egress-proxy allowlist, service sidecars, `foreman mcp import`.

## Worked examples

### Example 1: the daily flake bump fails, so an agent tries to fix it
**Today:** `.forgejo/workflows/update.yml` runs at 09:00 UTC. It does `nix flake update` and then `.forgejo/scripts/check-hosts.sh` (a dry-run of every host plus the devShell, with per-host logs printed in `::group::` blocks). If any host fails to evaluate, the job fails, nothing is committed, and it retries tomorrow. Build failures that only show up on hosts are a separate signal (example 2).

**Trigger: a token-authenticated webhook from CI.** This is the "automations kick things off with tokens" case. Add a last step to `update.yml`:
```yaml
- name: Report failure to foreman
  if: failure()
  run: curl -fsS -H "Authorization: Bearer ${{ secrets.RELAY_TRIGGER_TOKEN }}" -d @payload.json https://foreman.h.b.nel.family/api/v1/workflows/flake-bump-fix/trigger
```
- The payload is `{run_url, sha, failed_hosts, log_tail}`, and check-hosts writes `failed_hosts` to a file.
- The token is a foreman API token with exactly the scope `workflow:flake-bump-fix:trigger`, stored as a Forgejo Actions secret.
- I'm not relying on Forgejo's own action-run webhooks: their support on forgejo-lts is unverified, and an explicit step also carries the useful context.

**Workflow (YAML front-end), `workflows/flake-bump-fix.yaml`:**
```yaml
name: flake-bump-fix
triggers:
  - webhook: {auth: token}             # the CI step above
  - manual: {}
concurrency: {key: "'nix-config'", max: 1, strategy: queue}
singleton: {key: "'flake-bump-fix'", on_conflict: signal}  # a second failure while a fix is open is fed into the same session
environment: nix-config                # this repo's devShell image + romeo binary cache + .agents/skills
connections: [forgejo-bot]
steps:
  - id: checkout
    kind: git.checkout
    with: {repo: bcnelson/nix-config, ref: main, branch: "foreman/flake-fix-{{ run.date }}"}

  - id: reproduce
    kind: shell.run
    needs: [checkout]
    with:
      cmd: nix flake update && CHECK_FLAKE=. .forgejo/scripts/check-hosts.sh
      allow_failure: true
      parse: {failed_hosts: "file:failed-hosts.txt", log: tail(400)}

  - id: still_broken
    kind: switch
    needs: [reproduce]
    cases:
      - if: "steps.reproduce.exit_code == 0"
        then: notify_transient          # flaky input fetch, already fixed upstream, etc.

  - id: triage
    kind: llm.classify                  # cheap: local ollama, falling back to haiku
    needs: [still_broken]
    with:
      labels: [option_renamed, package_removed, upstream_build_break, input_api_change, hash_mismatch, unknown]
      input: "{{ steps.reproduce.log }}"

  - id: fix
    kind: agent.run
    needs: [triage]
    with:
      driver: claude
      session_key: "flake-fix/{{ run.date }}"
      permission_mode: acceptEdits
      budget_usd: 5
      timeout: 90m
      trust: repo                       # our own repo: load AGENTS.md + skills (bump-package, deploy-change)
      toolset: [foreman, nixos-search, nixcfg:read]
      prompt: |
        The daily flake bump fails to evaluate on {{ steps.reproduce.failed_hosts | join(", ") }}.
        Category guess: {{ steps.triage.label }}. Log tail attached.
        Fix it following AGENTS.md. Prefer: option renames, overlays/bumps, a nixpkgs patch,
        or pinning one input back as a last resort. Never touch sensitive.nix or secrets.
        Done = check-hosts.sh passes for ALL hosts. Explain the root cause.
      output_schema: {root_cause: str, fix_kind: enum, files: [str], confidence: low|med|high, followups: [str]}

  - id: verify
    kind: shell.run                     # don't trust the agent's word: re-run the gate independently
    needs: [fix]
    with: {cmd: "CHECK_FLAKE=. .forgejo/scripts/check-hosts.sh"}
    on_failure: {loop_back: fix, max_iters: 3, feed: "steps.verify.log"}   # loop_until green, same session

  - id: pr
    kind: forge.open_pr
    needs: [verify]
    with:
      title: "fix(flake): {{ steps.fix.output.root_cause | truncate(60) }}"
      body_template: pr-body.md.j2      # root cause, diff summary, cost, run link
      files: [flake.lock, "{{ steps.fix.output.files }}"]

  - id: risk
    kind: switch                        # decided: auto-merge low-risk fixes
    needs: [pr]
    cases:
      - if: >-
          steps.fix.output.confidence == 'high'
          && steps.pr.diff.files.all(f, f == 'flake.lock' || f.startsWith('overlays/bumps/') || f.startsWith('patches/'))
          && steps.pr.diff.lines_changed < 200
          && steps.fix.output.fix_kind != 'pin_input'
        then: {kind: forge.merge_pr, then: {kind: nixcfg.wait, with: {until: live}}}   # notify-after, not approve-before
      # anything else falls through to approval

  - id: approve
    kind: wait_for_approval
    needs: [risk]
    if: "steps.risk.matched == false"
    with:
      notify: [ntfy, matrix]
      form: {action: [merge, close, revise], note: text}
      timeout: 72h
      step_up: true                     # requires a fresh Authentik login

  - id: land
    kind: switch
    cases:
      - if: "steps.approve.action == 'merge'"
        then: {kind: forge.merge_pr, then: {kind: nixcfg.wait, with: {until: live}}}
      - if: "steps.approve.action == 'revise'"
        then: {kind: agent.continue, session_key: "flake-fix/{{ run.date }}", message: "{{ steps.approve.note }}", loop_back: verify}
on_failure:
  - kind: notify.ntfy
    with: {message: "flake-bump-fix gave up: {{ run.url }}"}
```

**What happens at runtime, and where durability matters:**
1. The CI step POSTs. Foreman authenticates the token, checks its scope, writes `audit_log`, creates the run, and records `trigger = token:forgejo-ci`.
2. `checkout` and `reproduce` run in a Podman sandbox from the `nix-config` image. The `/nix` cache volume keeps re-evaluation fast. Like check-hosts in CI, this needs about 2.5 GB per host evaluated in parallel, inside `foreman.slice`.
3. `triage` is about a cent of local-model work, and it steers the prompt.
4. `fix`:
   - Foreman records the claude `session_id` when `system/init` arrives, then streams the NDJSON into the live log.
   - If romeo reboots mid-fix (auto-update reboots!), the lease expires. The retry restores the branch, which is pushed as WIP after each agent turn, and runs `claude --resume <id>` with "continue". It doesn't start over.
5. `verify` is the independent gate. A failure feeds the log back into the *same* session up to 3 times (`loop_until`); after that, `on_failure` notifies.
6. `pr` + `approve`: the run **waits without holding a slot** for up to 72h. The ntfy notification has merge/close/revise buttons. A merge or approval needs a human session with step-up auth, never a token: approvals are a human-only area.
7. Merging into main is an ordinary push, so `check.yml` runs and the commit deploys through the normal pipeline. `nixcfg.wait --until live` closes the loop and posts the summary to the PR.
8. If tomorrow's bump fails again while this run still waits on approval, `singleton` + `signal` feeds the new log into this run instead of opening a second PR.

**SDK front-end equivalent (the same IR):**
```rust
#[foreman::workflow(singleton = "flake-bump-fix")]
async fn flake_bump_fix(ctx: Ctx, input: CiFailure) -> Result<()> {
    let ws = ctx.git().checkout("bcnelson/nix-config", "main").await?;
    let repro = ctx.shell(&ws).run("nix flake update && CHECK_FLAKE=. .forgejo/scripts/check-hosts.sh").allow_failure().await?;
    if repro.ok() { return ctx.notify().ntfy("bump failure was transient").await; }
    let mut session = ctx.agent("fix").claude().trust_repo().budget(5.0).start(prompt(&repro)).await?;
    for attempt in 0..3 {
        let v = ctx.checkpoint(("verify", attempt), ctx.shell(&ws).run("CHECK_FLAKE=. .forgejo/scripts/check-hosts.sh")).await?;
        if v.ok() { break; }
        session = session.continue_with(format!("still failing:\n{}", v.tail(200))).await?;
    }
    let pr = ctx.forge().open_pr(&ws, session.output::<FixReport>()?).await?;
    match ctx.wait_for_approval(pr.approval_form()).timeout(72.hours()).await? { /* merge / revise / close */ }
}
```

**New requirements this example surfaced** (now folded into the design):
- `trust: repo | untrusted` per agent step. Our own repo loads AGENTS.md, skills and hooks (including the guard hook, which then guards the agent too). Untrusted repos get `--bare` / an isolated HOME.
- `shell.run` needs `allow_failure` + `parse` (files and log tails as outputs).
- `on_failure.loop_back` / `agent.continue` lets one session iterate.
- `singleton.on_conflict: signal` routes a new trigger into an existing run.
- The agent pushes WIP after each turn, so a resume after a worker death keeps the files, not just the transcript.

### Example 2: a host fails to build or apply a deployed commit
- **Trigger:** Cadence (healthchecks on whiskey) already gets the failed auto-update run's last 10 KB. Add a Cadence webhook integration that posts to foreman with a token scoped to `workflow:host-deploy-failure:trigger`. Fallback: a foreman `poll` step on `nixcfg status` every 15 minutes.
- **Steps:**
  1. `nixcfg.host_status(host)`, then `ssh.exec(host, "journalctl -u auto-update -n 300")`, via the host-side ssh-mcp, which holds the credentials.
  2. `llm.classify`: build failure, OOM, network, wrong branch, retries exhausted, or reboot pending.
  3. A `switch` on the result:
     - **Build failure:** `agent.run` with the `diagnose-auto-update` skill. It reproduces with `just build-host <host>` and fixes as in example 1 (PR + approval).
     - **Retries exhausted or wrong branch:** there's no agent fix, because these are human-only actions per AGENTS.md. Foreman sends the exact one-line command from `nixcfg human <action>` in the ntfy message.
     - **whiskey OOM or V8:** notify with "preseed romeo" advice.
- **Shows:** routing with a cheap classifier, then using the agent only where it can actually act, and handing human-only steps back as one-liners.

### Example 3: "overlays/bumps/X.nix is obsolete" cleanup
- **Trigger:** cron daily, or an event emitted by `flake-bump-fix`/check when the warning appears in eval output.
- **Steps:**
  1. `shell.run` greps the eval warnings and gives the list of obsolete bumps.
  2. `map(bumps, concurrency: 2)`. For each bump: `git rm overlays/bumps/<attr>.nix`, then `just check-host` on the affected hosts. No agent at all; this is purely deterministic.
  3. One PR with everything, and `approval: never` for opening the PR (merging still needs approval).
- **Shows:** not everything needs an LLM. Deterministic steps in the same engine, with `map` fan-out.

### Example 4: Grafana alert triage
- **Trigger:** a Grafana contact point webhook (HMAC or token, scoped to `workflow:alert-triage:trigger`).
- **Steps:**
  1. `debounce(key: alertname+host, 5m)`, so a flapping alert yields one run.
  2. `grafana.query` (the PromQL/LogQL behind the alert, ±1h) and `ssh.exec` (read-only allowlisted commands).
  3. `agent.run` with `toolset: [grafana:read, ssh:read, nixcfg:read]`, `trust: repo`, `permission_mode: plan` (read-only). It writes findings and suggests a fix.
  4. A Matrix message with the findings, and buttons for "open a fix PR" (spawns `flake-bump-fix`-style fix workflow) or "ignore".
  5. `kv.set("alert-seen/<fingerprint>")`, so repeats within 24h only append to the same thread.
- **Shows:** a read-only agent, MCP tool filtering (`:read` toolsets), debounce, KV dedupe, and a human choosing whether to escalate to a write-capable agent.

### Example 5: review agent on PRs and pushes
- **Trigger:** a Forgejo webhook (HMAC) on `pull_request` for selected repos.
- **Steps:**
  1. `singleton(key: repo#pr, on_conflict: cancel_in_progress)`, so a new push cancels the stale review.
  2. `git.checkout`, then `agent.run(review, trust: untrusted for forks, output_schema: {verdict, issues[]})`, then `forge.status_comment` (a single living comment).
- **Shows:** cancel-in-progress concurrency, and per-trigger trust levels.

## Repo integration
- `pkgs/foreman/default.nix`: `rustPlatform.buildRustPackage` with `cargoLock`, fileset src, workspace build (copy `pkgs/spool/default.nix`). UI built by `buildNpmPackage` and passed in for rust-embed. Wire into `pkgs/default.nix` along with `foreman-test`.
- `modules/nixos/foreman.nix`: `services.bcnelson.foreman` (server + worker units, systemd hardening, Postgres `ensureDatabases`/`ensureUsers` with peer auth, a pg_dump timer like `nixos/romeo/services/linkwarden.nix:128`, a nginx vhost). Template: `modules/nixos/opengym.nix`.
- `nixos/romeo/services/foreman.nix`: host wiring, agenix secrets, rootless podman user, vhost on `foreman.h.b.nel.family` (tailnet-only) at first.
- `pkgs/foreman/nixos-test.nix`: a VM test with Postgres, a fake OIDC provider, a shell step through podman, and a fake agent that emits stream-json.
- A shared secret `secrets/store/shared/foreman_auth_client_secret.age` declared on both whiskey and romeo (generator `alnum`). That means `just generate-secrets`, then the human runs `just rekey`.

## Milestones
**Acceptance target (decided):** Example 1, flake-bump-fix, end to end on romeo. It gates M3 and drives what M1–M3 must deliver: a token trigger, the `nix-config` environment, the claude driver with resume, the verify loop, `forge.open_pr`/`merge_pr`, the risk-gated auto-merge, approval via ntfy, and `nixcfg.wait`. The auto-merge path posts an after-the-fact ntfy/Matrix summary with the PR link, so you can revert.

1. **M0 skeleton:** workspace, `foreman serve`/`worker`, migrations, Nix package, VM test harness, IR types.
2. **M1 engine core** (plus the principal/scope middleware, API tokens and HMAC webhook triggers, so automations can kick off runs from the start): DAG runs, SKIP LOCKED queue, leases and heartbeats, retries and timeouts, checkpoints, `shell` step in Podman, cron, CLI. Both front-ends land on the IR: the YAML loader and a minimal `foreman-sdk` (DAG + `ctx.checkpoint`), plus the worker protocol.
3. **M2 agents:** Claude and Codex drivers, the stream-json event log, sessions plus `--resume` after worker death, git workspace and branch output, `llm` steps via genai, providers registry, cost tracking.
4. **M3 waits and HITL:** waitpoints (sleep, event, approval, child), tool-approval bridge, ntfy/Matrix approvals, flow control (concurrency keys, rate limits, debounce, singleton).
5. **M4 UI + SSO + deploy:** SvelteKit UI (runs, DAG, live logs, approvals), OIDC, Authentik blueprint, romeo module, OTel and metrics.
6. **M5 extras:** MCP server for external agents (trigger, wait_for with a wait_id, as in nixcfg-mcp), workflows-as-tools, OpenBao refs, egress allowlist, systemd-run and microVM sandboxes, workflow git sync. (SDK `sleep`/`wait_for`/`spawn` land in M3 with waitpoints.)

Scope: single user, SSO-gated, with roles but no tenant isolation in the schema.

## Other features worth considering
- **Re-run from step / fork a run**: reuse earlier memoized outputs and re-execute from a chosen node. Cheap given the model, and very handy when iterating on prompts.
- **Artifacts**: files, diffs and reports from agents, stored on disk or in S3 and linked in the UI.
- **Budgets**: per-run, per-workflow and monthly caps that hard-stop agents (`--max-budget-usd` plus engine accounting).
- **Prompt/version pinning plus eval runs**: run the same workflow against N inputs and compare outputs and costs across models or providers.
- **Living status comment / draft PR** as the progress surface for repo-triggered workflows.
- **Interactive takeover**: attach to a paused agent session from the terminal (`claude --resume <id>` locally against a pulled transcript and branch).
- **Dry-run / plan mode** for workflows (agents in read-only permission mode).

## Verification
- `cargo test` (unit + sqlx tests against an ephemeral Postgres) inside `nix develop`.
- `nix build .#foreman-test` (VM test). The key cases: a worker killed mid-step leads to lease expiry, reclaim and a resumed agent session; an approval wait frees the slot and resumes on resolve; cron dedup; concurrency key limits.
- `just check-host romeo-2` / `whiskey-1`, then `nixcfg preseed romeo-2`, commit with a pathspec, push, and `nixcfg wait <sha> --until live`.
- End to end on romeo: log in through Authentik, trigger a sample "review this repo" workflow, watch the live log, approve a tool call from ntfy, and confirm the branch lands on Forgejo.

## Implementation notes (as built)

Where the implementation deliberately differs from the plan above:

- **Name and paths.** The project is `foreman` (crates `foreman-*`); the
  run-scoped agent gateway is `/agent-mcp/<run>` (not `/mcp/run/<run>`), so
  it can't collide with `/mcp`.
- **Worker protocol.** Workers talk to Postgres directly (claim with
  `SKIP LOCKED`, heartbeat the lease, write an outcome onto the task) instead
  of an HTTP long-poll protocol: every worker runs on a host with the
  database, and it removes a whole layer. Remote workers can still be added
  behind the same task table later.
- **Outcomes, not state.** Workers never touch steps; the engine applies
  outcomes (retries, loop-backs, failure handling, completion) in one
  transaction per run. Steps carry a `generation` so a late outcome from
  before a loop-back can never land on the reset step.
- **Containers.** The Podman backend shells out to `podman run --userns=keep-id`
  rather than using bollard; images are Nix `dockerTools` archives loaded on
  first use. The worker unit drops the /proc- and /sys-masking systemd
  hardening when Podman is enabled (crun needs them unmasked); the slice,
  ProtectSystem and the containers do the confining.
- **Workflow shape.** Kind-specific arguments live under `with:`; branches
  are `if:` steps with GitHub-Actions-style skip propagation; loop-backs are
  a step field (`loop_back: {to, max_iters, when}`) rather than a
  `with.on_failure` key.
- **Templates** use minijinja's SemiStrict mode: a typo fails the step, but
  `{% if feedback.fix %}` can test optional values.
- **UI.** Server-rendered HTML with one inline script (the live log over
  SSE) instead of a SvelteKit SPA. No build toolchain, nothing to embed.
- **OIDC.** Hand-rolled authorization code + PKCE (the ID token arrives over
  the TLS back-channel, per OIDC Core 3.1.3.7); machine JWTs are verified
  against the issuer's JWKS with `jsonwebtoken`. Sessions live in Postgres.
- **SDK durability.** `ctx.sleep` / `wait_for_event` / `wait_run` suspend
  the task (it goes back to the queue with `available_at` and the slot is
  freed) and the body re-runs from the top later; `checkpoint`s make that
  cheap. No determinism rule, as planned.
- **Not built yet:** tool approval policies inside agent sessions
  (`--permission-prompt-tool` bridged to approvals), proxied remote MCP
  servers with connection auth, OpenBao secret references, egress
  allowlists, the systemd-run and microVM backends, prepared-environment
  snapshots and warm pools, `agent.best_of_n`, `poll` triggers.
