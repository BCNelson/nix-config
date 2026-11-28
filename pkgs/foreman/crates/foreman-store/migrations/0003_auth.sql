-- Browser sessions (OIDC logins) and in-flight OIDC authorization requests.
CREATE TABLE web_sessions (
    id_hash     bytea PRIMARY KEY,
    subject     text NOT NULL,
    name        text,
    email       text,
    roles       text[] NOT NULL,
    csrf        text NOT NULL,
    auth_time   timestamptz NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    expires_at  timestamptz NOT NULL
);
CREATE INDEX web_sessions_expiry ON web_sessions (expires_at);

CREATE TABLE oidc_logins (
    state       text PRIMARY KEY,
    nonce       text NOT NULL,
    verifier    text NOT NULL,
    return_to   text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);
