-- OAuth 2.1 for remote MCP clients (src/oauth.rs): claude.ai, Claude Duet and
-- other hosted agents that cannot hold the static bearer token.

-- Clients register themselves (RFC 7591 dynamic registration). All are public
-- clients (PKCE, no secret); what keeps strangers out is the authentik login
-- at /oauth/authorize and the redirect URI allowlist.
CREATE TABLE oauth_clients (
    client_id     text PRIMARY KEY,
    name          text NOT NULL DEFAULT '',
    redirect_uris text[] NOT NULL,
    created_at    timestamptz NOT NULL DEFAULT now()
);

-- Authorization codes: single use, a few minutes long.
CREATE TABLE oauth_codes (
    code_hash    text PRIMARY KEY,
    client_id    text NOT NULL REFERENCES oauth_clients ON DELETE CASCADE,
    username     text NOT NULL,
    redirect_uri text NOT NULL,
    challenge    text NOT NULL,
    scope        text NOT NULL DEFAULT '',
    expires_at   timestamptz NOT NULL
);

-- Access and refresh tokens, stored as SHA-256 hashes. A `family` is one
-- connection (one consent): refreshing rotates tokens within it, and revoking
-- a connection revokes the whole family.
CREATE TABLE oauth_tokens (
    token_hash   text PRIMARY KEY,
    kind         text NOT NULL CHECK (kind IN ('access', 'refresh')),
    family       uuid NOT NULL,
    client_id    text NOT NULL REFERENCES oauth_clients ON DELETE CASCADE,
    username     text NOT NULL,
    scope        text NOT NULL DEFAULT '',
    expires_at   timestamptz NOT NULL,
    revoked_at   timestamptz,
    created_at   timestamptz NOT NULL DEFAULT now(),
    last_used_at timestamptz
);
CREATE INDEX oauth_tokens_family ON oauth_tokens (family);
