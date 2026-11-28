-- Foreman M0 schema: definitions, runs, the DAG state, the task queue and
-- checkpoints. Pre-release: until foreman is first deployed this file may be
-- edited in place; after that, only new migrations.
--
-- Invariants the engine (M1) relies on:
--   * Postgres is the only source of truth; workers hold leases, not state.
--   * A task is claimed with FOR UPDATE SKIP LOCKED and owned until
--     lease_expires_at; an expired lease is reclaimable (at-least-once).
--   * A completed step's output never changes, so it is safe to memoize.

CREATE TABLE workflows (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL,
    version     integer NOT NULL,
    -- The IR (foreman_core::Workflow) as JSON; runs pin a version.
    spec        jsonb NOT NULL,
    -- 'yaml:<path>' or 'worker:<name>' (SDK registration).
    source      text NOT NULL,
    spec_hash   text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    UNIQUE (name, version),
    -- Re-registering an identical spec reuses the version instead of minting one.
    UNIQUE (name, spec_hash)
);

CREATE TYPE run_status AS ENUM ('queued', 'running', 'waiting', 'succeeded', 'failed', 'cancelled');

CREATE TABLE runs (
    id               uuid PRIMARY KEY DEFAULT uuidv7(),
    workflow_id      bigint NOT NULL REFERENCES workflows (id),
    status           run_status NOT NULL DEFAULT 'queued',
    input            jsonb NOT NULL DEFAULT '{}',
    -- Who or what started it: 'user:<sub>', 'token:<id>', 'cron:<id>', 'run:<parent>'.
    triggered_by     text NOT NULL,
    concurrency_key  text,
    singleton_key    text,
    dedup_key        text,
    parent_run_id    uuid REFERENCES runs (id),
    error            jsonb,
    created_at       timestamptz NOT NULL DEFAULT now(),
    started_at       timestamptz,
    finished_at      timestamptz
);
CREATE UNIQUE INDEX runs_dedup ON runs (workflow_id, dedup_key) WHERE dedup_key IS NOT NULL;
-- At most one live run per singleton key.
CREATE UNIQUE INDEX runs_singleton_live ON runs (workflow_id, singleton_key)
    WHERE singleton_key IS NOT NULL AND status IN ('queued', 'running', 'waiting');
CREATE INDEX runs_concurrency_live ON runs (workflow_id, concurrency_key)
    WHERE status IN ('queued', 'running', 'waiting');
CREATE INDEX runs_by_status ON runs (status, created_at);

CREATE TYPE step_status AS ENUM ('pending', 'ready', 'running', 'waiting', 'completed', 'failed', 'skipped', 'cancelled');

-- One row per DAG node per run. Readiness ("every need is terminal") is
-- recomputed in SQL whenever a step finishes.
CREATE TABLE steps (
    run_id       uuid NOT NULL REFERENCES runs (id) ON DELETE CASCADE,
    step_id      text NOT NULL,
    status       step_status NOT NULL DEFAULT 'pending',
    attempt      integer NOT NULL DEFAULT 0,
    -- How many times a loop_back has re-entered this step.
    iteration    integer NOT NULL DEFAULT 0,
    output       jsonb,
    error        jsonb,
    started_at   timestamptz,
    finished_at  timestamptz,
    PRIMARY KEY (run_id, step_id)
);

-- The queue. One row per attempt to execute a step.
CREATE TABLE tasks (
    id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id            uuid NOT NULL,
    step_id           text NOT NULL,
    attempt           integer NOT NULL,
    -- Worker routing (trust zone); workers claim only their tags.
    tag               text NOT NULL DEFAULT 'default',
    priority          smallint NOT NULL DEFAULT 0,
    available_at      timestamptz NOT NULL DEFAULT now(),
    lease_owner       text,
    lease_expires_at  timestamptz,
    created_at        timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (run_id, step_id) REFERENCES steps (run_id, step_id) ON DELETE CASCADE,
    UNIQUE (run_id, step_id, attempt)
);
-- The claim query: unleased (or lease expired), available, by tag and priority.
CREATE INDEX tasks_claim ON tasks (tag, priority DESC, available_at) WHERE lease_owner IS NULL;
CREATE INDEX tasks_leases ON tasks (lease_expires_at) WHERE lease_owner IS NOT NULL;

-- Memoized sub-results inside a step (Absurd-style): a name repeated in a
-- loop gets seq 0, 1, 2, ... so `iteration` and `iteration#2` don't collide.
CREATE TABLE checkpoints (
    run_id      uuid NOT NULL,
    step_id     text NOT NULL,
    name        text NOT NULL,
    seq         integer NOT NULL DEFAULT 0,
    value       jsonb NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (run_id, step_id) REFERENCES steps (run_id, step_id) ON DELETE CASCADE,
    PRIMARY KEY (run_id, step_id, name, seq)
);

-- Workers wake on this instead of polling tightly; the payload is the tag.
CREATE FUNCTION tasks_notify() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_notify('foreman_tasks', NEW.tag);
    RETURN NULL;
END
$$;
CREATE TRIGGER tasks_notify AFTER INSERT ON tasks FOR EACH ROW EXECUTE FUNCTION tasks_notify();
