-- almanac: a personal knowledge graph.
--
-- Extensions (vector, pg_trgm) are created by the NixOS module as the
-- postgres superuser before the service starts: pgvector is not a trusted
-- extension, so the almanac role cannot create it itself.

-- The catalog: composable traits and the types built from them. Builtin
-- entries are seeded from the bundled/Nix catalog on every start; approved
-- proposals land here with origin = 'proposal'.
CREATE TABLE traits (
    name        text PRIMARY KEY,
    definition  jsonb NOT NULL,
    origin      text NOT NULL DEFAULT 'builtin',
    updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE types (
    name        text PRIMARY KEY,
    definition  jsonb NOT NULL,
    origin      text NOT NULL DEFAULT 'builtin',
    updated_at  timestamptz NOT NULL DEFAULT now()
);

-- New traits/types an agent wants. Only a human approves them (CLI).
CREATE TABLE proposals (
    id          uuid PRIMARY KEY,
    kind        text NOT NULL CHECK (kind IN ('trait', 'type')),
    name        text NOT NULL,
    definition  jsonb NOT NULL,
    rationale   text NOT NULL DEFAULT '',
    proposed_by text NOT NULL,
    status      text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    created_at  timestamptz NOT NULL DEFAULT now(),
    decided_at  timestamptz
);

-- Nodes: anything with an identity. `labels` is the type's traits plus any
-- extra traits on this node, kept denormalised for trait queries.
CREATE TABLE nodes (
    id          uuid PRIMARY KEY,
    type        text NOT NULL REFERENCES types (name) ON UPDATE CASCADE,
    extra_traits text[] NOT NULL DEFAULT '{}',
    labels      text[] NOT NULL DEFAULT '{}',
    name        text NOT NULL,
    aliases     text[] NOT NULL DEFAULT '{}',
    props       jsonb NOT NULL DEFAULT '{}',
    created_at  timestamptz NOT NULL DEFAULT now(),
    updated_at  timestamptz NOT NULL DEFAULT now(),
    deleted_at  timestamptz
);
CREATE INDEX nodes_type ON nodes (type) WHERE deleted_at IS NULL;
CREATE INDEX nodes_labels ON nodes USING gin (labels) WHERE deleted_at IS NULL;
CREATE INDEX nodes_props ON nodes USING gin (props jsonb_path_ops);
CREATE INDEX nodes_name_trgm ON nodes USING gin (lower(name) gin_trgm_ops);
-- array_to_string is only STABLE, so aliases go through an immutable wrapper.
CREATE FUNCTION almanac_join(text[]) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT array_to_string($1, ' ') $$;
CREATE INDEX nodes_alias_trgm ON nodes USING gin (lower(almanac_join(aliases)) gin_trgm_ops);

-- Edges: typed, directed, with properties and an optional validity window
-- (lived_at from/to). Ending a relation sets valid_to; deleting it is for
-- mistakes.
CREATE TABLE edges (
    id          uuid PRIMARY KEY,
    src         uuid NOT NULL REFERENCES nodes (id),
    type        text NOT NULL,
    dst         uuid NOT NULL REFERENCES nodes (id),
    props       jsonb NOT NULL DEFAULT '{}',
    valid_from  date,
    valid_to    date,
    created_at  timestamptz NOT NULL DEFAULT now(),
    deleted_at  timestamptz
);
CREATE INDEX edges_src ON edges (src, type) WHERE deleted_at IS NULL;
CREATE INDEX edges_dst ON edges (dst, type) WHERE deleted_at IS NULL;

-- Events: something that happened to a node at a time (a filter change, a
-- GPU swap). `refs` links other nodes by role (vendor, part, ...), mirrored in
-- event_refs for backlinks.
CREATE TABLE events (
    id          uuid PRIMARY KEY,
    node_id     uuid NOT NULL REFERENCES nodes (id),
    kind        text NOT NULL,
    at          timestamptz NOT NULL,
    props       jsonb NOT NULL DEFAULT '{}',
    note        text NOT NULL DEFAULT '',
    created_at  timestamptz NOT NULL DEFAULT now(),
    deleted_at  timestamptz
);
CREATE INDEX events_node ON events (node_id, at DESC) WHERE deleted_at IS NULL;
CREATE INDEX events_kind ON events (kind, at DESC) WHERE deleted_at IS NULL;

CREATE TABLE event_refs (
    event_id    uuid NOT NULL REFERENCES events (id),
    role        text NOT NULL,
    node_id     uuid NOT NULL REFERENCES nodes (id),
    PRIMARY KEY (event_id, role, node_id)
);
CREATE INDEX event_refs_node ON event_refs (node_id);

-- Every change, append-only: the undo log and the audit trail.
CREATE TABLE revisions (
    id           bigserial PRIMARY KEY,
    entity_kind  text NOT NULL,
    entity_id    text NOT NULL,
    op           text NOT NULL,
    before       jsonb,
    after        jsonb,
    actor        text NOT NULL,
    changeset_id uuid,
    run_id       uuid,
    reason       text NOT NULL DEFAULT '',
    at           timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX revisions_entity ON revisions (entity_kind, entity_id, id DESC);

-- Search documents: one short text card per node and per event. Keyword
-- search works from the moment a card is written; the embedding worker fills
-- `embedding` asynchronously (rows with NULL are its queue).
CREATE TABLE docs (
    owner_kind  text NOT NULL CHECK (owner_kind IN ('node', 'event')),
    owner_id    uuid NOT NULL,
    node_id     uuid NOT NULL,
    text        text NOT NULL,
    tsv         tsvector GENERATED ALWAYS AS (to_tsvector('english', text)) STORED,
    embedding   vector(768),
    model       text,
    attempts    int NOT NULL DEFAULT 0,
    updated_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (owner_kind, owner_id)
);
CREATE INDEX docs_tsv ON docs USING gin (tsv);
CREATE INDEX docs_embedding ON docs USING hnsw (embedding vector_cosine_ops);
CREATE INDEX docs_pending ON docs (updated_at) WHERE embedding IS NULL;

-- Librarian and code runs, for review, ratings and (later) few-shot recall.
CREATE TABLE runs (
    id          uuid PRIMARY KEY,
    kind        text NOT NULL,
    input       text NOT NULL,
    output      jsonb,
    steps       jsonb NOT NULL DEFAULT '[]',
    model       text,
    status      text NOT NULL DEFAULT 'running',
    actor       text NOT NULL,
    rating      int,
    feedback    text,
    started_at  timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz
);
CREATE INDEX runs_started ON runs (started_at DESC);
