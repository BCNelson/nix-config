-- Engine state for M1-M3. 0001 is already applied on romeo, so it stays as is
-- and everything new goes here.

-- Runs: per-run context (loop-back feedback, signals), a dirty flag the
-- engine drains, and debounce / delayed starts.
ALTER TABLE runs
    ADD COLUMN context      jsonb NOT NULL DEFAULT '{}',
    ADD COLUMN dirty        boolean NOT NULL DEFAULT true,
    ADD COLUMN start_after  timestamptz NOT NULL DEFAULT now(),
    ADD COLUMN debounce_key text;
CREATE INDEX runs_dirty ON runs (created_at) WHERE dirty;
CREATE UNIQUE INDEX runs_debounce_pending ON runs (workflow_id, debounce_key)
    WHERE debounce_key IS NOT NULL AND status = 'queued';

-- Steps remember which section they belong to, whether a loop_back has been
-- evaluated for their latest finish, and when a retry may start.
-- `generation` bumps every time a loop-back resets the step, so a late
-- outcome from a task of an earlier generation is never applied to it.
ALTER TABLE steps
    ADD COLUMN section      text NOT NULL DEFAULT 'main',
    ADD COLUMN loop_checked boolean NOT NULL DEFAULT false,
    ADD COLUMN generation   integer NOT NULL DEFAULT 0;

-- Tasks: an explicit lifecycle instead of "lease_owner IS NULL".
CREATE TYPE task_status AS ENUM ('queued', 'leased', 'done');
DROP INDEX tasks_claim;
DROP INDEX tasks_leases;
ALTER TABLE tasks DROP CONSTRAINT tasks_run_id_step_id_attempt_key;
ALTER TABLE tasks
    ADD COLUMN generation       integer NOT NULL DEFAULT 0,
    ADD COLUMN status           task_status NOT NULL DEFAULT 'queued',
    ADD COLUMN kind             text NOT NULL DEFAULT '',
    -- The step's `with:`, already rendered by the engine.
    ADD COLUMN input            jsonb NOT NULL DEFAULT '{}',
    ADD COLUMN timeout_ms       bigint,
    ADD COLUMN cancel_requested boolean NOT NULL DEFAULT false;
ALTER TABLE tasks ADD CONSTRAINT tasks_attempt_unique UNIQUE (run_id, step_id, generation, attempt);
CREATE INDEX tasks_claim ON tasks (tag, priority DESC, available_at) WHERE status = 'queued';
CREATE INDEX tasks_leases ON tasks (lease_expires_at) WHERE status = 'leased';

-- Waits that free the worker slot: approvals, events, sleeps, child runs.
CREATE TYPE waitpoint_kind AS ENUM ('approval', 'event', 'sleep', 'child');
CREATE TABLE waitpoints (
    id           uuid PRIMARY KEY DEFAULT uuidv7(),
    run_id       uuid NOT NULL,
    step_id      text NOT NULL,
    iteration    integer NOT NULL,
    kind         waitpoint_kind NOT NULL,
    -- approval: {form, step_up, title}; event: {key, filter}; child: {run_id}
    spec         jsonb NOT NULL DEFAULT '{}',
    timeout_at   timestamptz,
    resolved_at  timestamptz,
    resolution   jsonb,
    resolved_by  text,
    created_at   timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (run_id, step_id) REFERENCES steps (run_id, step_id) ON DELETE CASCADE
);
CREATE INDEX waitpoints_open ON waitpoints (kind, timeout_at) WHERE resolved_at IS NULL;

-- Events are kept, so a waiter that starts after the emit still matches.
CREATE TABLE events (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    key         text NOT NULL,
    payload     jsonb NOT NULL DEFAULT '{}',
    emitted_by  text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX events_by_key ON events (key, created_at);

-- An agent session is a keyed actor: one runner at a time per key, and the
-- driver's session id survives worker deaths so a retry can --resume.
CREATE TABLE agent_sessions (
    key         text PRIMARY KEY,
    driver      text NOT NULL,
    session_id  text,
    run_id      uuid,
    lock_owner  text,
    lock_until  timestamptz,
    total_cost_usd double precision NOT NULL DEFAULT 0,
    updated_at  timestamptz NOT NULL DEFAULT now()
);

-- Everything a step prints or an agent streams. Retention by time
-- (engine janitor); partitioning can come later without changing readers.
CREATE TABLE run_log (
    id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id   uuid NOT NULL REFERENCES runs (id) ON DELETE CASCADE,
    step_id  text,
    ts       timestamptz NOT NULL DEFAULT now(),
    stream   text NOT NULL,
    line     text NOT NULL
);
CREATE INDEX run_log_by_run ON run_log (run_id, id);

CREATE FUNCTION run_log_notify() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_notify('foreman_log', NEW.run_id::text);
    RETURN NULL;
END
$$;
CREATE TRIGGER run_log_notify AFTER INSERT ON run_log FOR EACH ROW EXECUTE FUNCTION run_log_notify();

CREATE FUNCTION runs_notify() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.dirty THEN
        PERFORM pg_notify('foreman_runs', NEW.id::text);
    END IF;
    RETURN NULL;
END
$$;
CREATE TRIGGER runs_notify AFTER INSERT OR UPDATE OF dirty ON runs FOR EACH ROW EXECUTE FUNCTION runs_notify();

-- API tokens: opaque random strings, only their SHA-256 is stored.
CREATE TABLE api_tokens (
    id            uuid PRIMARY KEY DEFAULT uuidv7(),
    name          text NOT NULL,
    hash          bytea NOT NULL UNIQUE,
    scopes        text[] NOT NULL,
    created_by    text NOT NULL,
    created_at    timestamptz NOT NULL DEFAULT now(),
    expires_at    timestamptz,
    last_used_at  timestamptz,
    revoked_at    timestamptz
);

CREATE TABLE audit_log (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ts         timestamptz NOT NULL DEFAULT now(),
    principal  text NOT NULL,
    action     text NOT NULL,
    target     text,
    detail     jsonb NOT NULL DEFAULT '{}'
);
CREATE INDEX audit_log_ts ON audit_log (ts);

-- Cron: one row per (workflow, trigger index); the engine claims due rows.
CREATE TABLE schedules (
    workflow      text NOT NULL,
    trigger_index integer NOT NULL,
    pattern       text NOT NULL,
    timezone      text,
    next_fire_at  timestamptz NOT NULL,
    PRIMARY KEY (workflow, trigger_index)
);

-- Durable per-namespace state for kv.* steps ("last seen", dedupe sets).
CREATE TABLE kv (
    namespace   text NOT NULL,
    key         text NOT NULL,
    value       jsonb NOT NULL,
    updated_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (namespace, key)
);


-- Workers only report outcomes; the engine applies them (retries,
-- loop-backs, run completion) so that logic lives in one place.
ALTER TABLE tasks
    ADD COLUMN outcome jsonb,
    ADD COLUMN applied boolean NOT NULL DEFAULT false;
CREATE INDEX tasks_unapplied ON tasks (run_id) WHERE status = 'done' AND NOT applied;
