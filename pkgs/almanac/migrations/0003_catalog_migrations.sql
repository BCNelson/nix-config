-- Catalog migrations (src/views.rs) that have run, so each runs once.
CREATE TABLE catalog_migrations (
    name         text PRIMARY KEY,
    changeset_id uuid,
    summary      text NOT NULL DEFAULT '',
    applied_at   timestamptz NOT NULL DEFAULT now()
);
