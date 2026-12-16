# almanac

A personal knowledge graph for agents: lots of small, structured facts about
people, places, appliances, computers, vehicles, trips and accounts, the
relations between them, and the events that happen to them (maintenance,
upgrades, repairs). Served over MCP from romeo
(`https://almanac.h.b.nel.family/mcp`): our own agents from LAN + tailnet
with a bearer token, hosted ones (claude.ai, Claude Duet) with OAuth.

## Model

- **Nodes** have a type, a name, aliases and props (`jsonb`).
- **Edges** are typed and directed, with props and an optional validity window
  (`valid_from`/`valid_to`, e.g. lived at).
- **Events** happen to a node at a time and can reference other nodes by role
  (`vendor`, `part`).
- **Traits** are small reusable shapes (fields, edges, event kinds). A **type**
  is a list of traits plus its own fields: `appliance = product + acquired +
  warrantied + located + maintainable + …`. Queries work across traits: everything `warrantied`
  whose warranty ends this year, whatever its type.
- **Ref fields** (`location: ref<place>`) are stored as edges, so backlinks work.
- Every change is a row in `revisions` (who, when, before, after, why).

The bundled catalog is `catalog/core.json`; hosts can add files
(`services.bcnelson.almanac.catalogFiles`). Agents propose new traits/types
with `propose_type`; a human approves them on romeo:

```
sudo -u almanac almanac proposals list
sudo -u almanac almanac proposals approve <id>
```

Schema design (rules, the computers and home areas, their questions):
`SCHEMA.md`. Field specs can be `unique` (identity keys such as `serial`: a
second node with the value is refused, `resolve` matches on it), ref fields
can keep `history` (replacing ends the old edge and dates the new one, with
`as_of`) and carry typed `edge_fields` (a drive's vdev in a pool), and strings
can have `suggestions`. Catalog changes that reshape data ship as migrations
(`catalog/migrations/*.ts`, SDK code run once at startup and recorded).

## Views

Saved views are named SDK functions in the catalog (`views`): derived facts
that are computed, never stored, such as `computerSummary`,
`storage_poolSummary`, `maintenanceDue`, `warrantiesExpiring`. They run as
`kb.views.<name>(args)` in the sandbox, `run_view` over MCP and in the web UI
(a view named `<type>Summary` is shown on that type's pages; Home shows what
needs attention).

## Search

Every node and event has a short text card (`docs`): keyword search (Postgres
FTS) works as soon as it is written, and the embedding worker fills in a
`nomic-embed-text` vector from Ollama shortly after. `search` fuses both with
reciprocal rank fusion; `resolve` turns "the fridge" into node candidates
(exact alias, trigram and semantic similarity) so writers update instead of
duplicating. Creating a node with the same type and name as an existing one is
refused.

## Tools

Direct (no model involved): `search`, `resolve`, `get`, `find`, `neighbors`,
`path`, `events`, `history`, `catalog`, `apply_changes`, `run_code`,
`commit_changeset`, `discard_changeset`, `propose_type`, `list_proposals`,
`list_runs`, `rate_run`.

Librarian (an LLM writing SDK code): `ask` and `remember` only.

## Documents

Manuals, contracts, receipts: `document` nodes (trait `stored_file`) linked
`about` the things they concern. The bytes live in a **document store**;
several run at once, each implementing the `DocStore` trait (`src/stores.rs`)
and declaring its capabilities (upload, own search, OCR, which types it can
read text from, thumbnails), which callers check instead of the store's kind.

| Store kind | Holds | Text | Search |
|---|---|---|---|
| `paperless` | paperless-ngx documents, linked by id (never copied) | Paperless' OCR content | Paperless' index, plus almanac's |
| `fs` | plain files, content-addressed (`<sha256>.<ext>`) | text formats, `pdftotext` for PDFs (no OCR) | almanac's index |

Uploading an image to a store without OCR works but warns that it will not be
searchable and names a store that could read it. Text is extracted in the
background (`doc_text`), split into overlapping chunks in `docs`, embedded like
everything else, and re-extracted when Paperless changes its copy or the
document is renamed. Agents use `document_stores`, `search_documents`,
`read_document`, `attach_document`, `upload_document` (and
`kb.documents.*` in the sandbox); the web UI has a Documents panel on every
node and a Documents page. Files are served through almanac
(`/api/documents/<id>/file`), so browsers never need store credentials.

## Web UI

`/` serves a single page (no build step, `web/index.html`, embedded in the
binary) backed by a JSON API under `/api`: search, browse by type, node pages
(edit props and refs, add relations and events, history), create forms
generated from the catalog, ask/remember with ratings, activity, runs and the
catalog with proposals. `/api` accepts the bearer token, or an
`X-Authentik-Username` header from nginx forward auth (romeo gates `/` with
authentik; `/mcp` never uses forward auth). Web edits are attributed `web:<user>`.

## Hosted clients (OAuth)

claude.ai and Claude Duet call connectors from Anthropic's cloud, so they
cannot use the static token. With `oauth.enable` almanac is its own small
OAuth 2.1 server (`src/oauth.rs`), following the MCP authorization spec:

- `/mcp` without a valid token answers 401 with
  `WWW-Authenticate: Bearer resource_metadata=".../.well-known/oauth-protected-resource/mcp"`.
- `/.well-known/oauth-protected-resource[/mcp]` (RFC 9728) and
  `/.well-known/oauth-authorization-server` (RFC 8414) describe it.
- `/oauth/register` is dynamic client registration (RFC 7591), limited to
  allowlisted redirect URIs (claude.ai's callback and loopback); every
  client is public and must use PKCE S256.
- `/oauth/authorize` checks the request, parks it and redirects to
  `/oauth/consent/<id>`, which is behind authentik forward auth (a plain
  path, because the sign-in round trip drops a return URL's query string).
- `/oauth/token`: one-hour access tokens, 30-day refresh tokens rotated on
  each use. Tokens are stored as SHA-256 hashes.

nginx lets Anthropic's egress ranges (and LAN/tailnet) reach `/mcp`, the
metadata, registration and token endpoints, opens `/oauth/authorize`,
`/oauth/consent/` and authentik's outpost paths to any browser, and keeps the web UI LAN +
tailnet. OAuth writes are attributed `mcp:<client>@<user>`. The web UI's
Connections page lists connections and revokes them.

To connect: in claude.ai, Settings → Connectors → Add custom connector, URL
`https://almanac.h.b.nel.family/mcp`, no client ID. Claude Duet uses the
same account connectors.

## Sandbox

`run_code` runs a TypeScript function body in Deno with a generated, typed SDK
(`catalog` with `format: typescript`). The process has no network, environment,
subprocess or file access beyond its own session directory; every SDK call is
answered by the server over stdio, with row limits. Code is type-checked first
(`deno check`), and type errors come back instead of a result. Writes are only
queued (`kb.propose.*`, `kb.preview()`); a separate `commit_changeset` applies
them. Sessions keep a `session` object and the pending changeset between runs
and expire after 30 idle minutes.

## Librarian

`ask`/`remember` run a small agent loop against an OpenAI-compatible endpoint
(on romeo: Bifrost, `gemma4:12b`, local only). It writes SDK code, reads the
results, and for `remember` previews and commits a changeset, or replies with
`QUESTION:` when something is ambiguous. Every run is logged in `runs`
(input, code, results, answer); `rate_run` attaches a 1-5 rating. These logs
are the raw material for an eval set and few-shot examples later.

## Development

```
cargo test                                   # catalog, validation, TS generation
almanac catalog typescript > kb.d.ts         # the SDK declarations
nix build .#almanac-test -L                  # VM test with the real module
```

Local server: a Postgres with `vector` and `pg_trgm`, then
`ALMANAC_DATABASE_URL=... ALMANAC_STATE_DIR=... ALMANAC_DENO=$(which deno) almanac serve`.

Changing the embedding model to one with a different dimension needs a
migration (the column is `vector(768)`).
