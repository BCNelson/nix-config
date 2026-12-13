-- Documents: files held by a document store (paperless-ngx, plain files on
-- romeo), represented in the graph as `document` nodes. Their text is split
-- into chunks that live in `docs` next to the node and event cards, so search
-- and the embedding worker treat them like everything else.

ALTER TABLE docs DROP CONSTRAINT docs_owner_kind_check;
ALTER TABLE docs ADD CONSTRAINT docs_owner_kind_check CHECK (owner_kind IN ('node', 'event', 'chunk'));
-- Order of a chunk within its document (NULL for cards).
ALTER TABLE docs ADD COLUMN seq int;

-- Extracted text per document node: what was extracted, from which store
-- object, and when. A row whose store/key no longer matches the node's props
-- (or that is missing) is the extraction worker's queue.
CREATE TABLE doc_text (
    node_id         uuid PRIMARY KEY REFERENCES nodes (id),
    store           text NOT NULL,
    key             text NOT NULL,
    status          text NOT NULL CHECK (status IN ('ok', 'empty', 'error')),
    error           text,
    text            text NOT NULL DEFAULT '',
    chunks          int NOT NULL DEFAULT 0,
    source_modified text,
    extracted_at    timestamptz NOT NULL DEFAULT now()
);
