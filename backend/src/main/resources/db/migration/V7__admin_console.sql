-- Back-office console for Egypt Post and every later integration (V6 is used by the Kubernetes branch).
--  * console staff sign in with password + authenticator app (TOTP), separately from app users;
--  * each integration has settings and encrypted secrets per environment (SANDBOX, LIVE);
--  * a change to LIVE is proposed by one admin and applied only when a second admin approves it;
--  * every console action lands in a hash-chained, append-only audit log.

-- ---------------------------------------------------------------- console staff
CREATE TABLE admin_user (
    id               UUID PRIMARY KEY,
    email            VARCHAR(120) NOT NULL UNIQUE,
    display_name     VARCHAR(80)  NOT NULL,
    role             VARCHAR(12)  NOT NULL CHECK (role IN ('VIEWER', 'OPERATOR', 'ADMIN')),
    password_hash    TEXT         NOT NULL,
    must_change_password BOOLEAN  NOT NULL DEFAULT TRUE,
    totp_secret_enc  TEXT,                        -- AES-GCM; NULL until the authenticator app is enrolled
    failed_logins    INTEGER      NOT NULL DEFAULT 0,
    locked_until     TIMESTAMPTZ,
    last_totp_step   BIGINT,                      -- stops a code being used twice
    active           BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at       TIMESTAMPTZ  NOT NULL DEFAULT now(),
    last_login_at    TIMESTAMPTZ
);

CREATE TABLE admin_session (
    id            UUID PRIMARY KEY,
    admin_id      UUID        NOT NULL REFERENCES admin_user (id),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_seen_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at    TIMESTAMPTZ NOT NULL,           -- absolute limit (8 hours)
    revoked_at    TIMESTAMPTZ,
    ip            VARCHAR(64),
    user_agent    VARCHAR(200)
);
CREATE INDEX admin_session_admin_idx ON admin_session (admin_id);

-- ---------------------------------------------------------------- integrations
CREATE TABLE integration (
    key           VARCHAR(40) PRIMARY KEY,
    display_name  VARCHAR(80) NOT NULL,
    category      VARCHAR(20) NOT NULL,
    enabled       BOOLEAN     NOT NULL DEFAULT FALSE,
    active_env    VARCHAR(8)  NOT NULL DEFAULT 'SANDBOX' CHECK (active_env IN ('SANDBOX', 'LIVE')),
    registered_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE integration_setting (
    integration_key VARCHAR(40)  NOT NULL REFERENCES integration (key),
    env             VARCHAR(8)   NOT NULL CHECK (env IN ('SANDBOX', 'LIVE')),
    name            VARCHAR(60)  NOT NULL,
    value           TEXT         NOT NULL,
    updated_at      TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_by      UUID,
    PRIMARY KEY (integration_key, env, name)
);

-- A secret is never stored or shown in clear. Rotation keeps the previous value for a grace period,
-- so a partner can switch over without failed calls.
CREATE TABLE integration_secret (
    id              UUID PRIMARY KEY,
    integration_key VARCHAR(40) NOT NULL REFERENCES integration (key),
    env             VARCHAR(8)  NOT NULL CHECK (env IN ('SANDBOX', 'LIVE')),
    name            VARCHAR(60) NOT NULL,
    ciphertext      TEXT        NOT NULL,
    fingerprint     VARCHAR(16) NOT NULL,        -- keyed hash prefix, to tell values apart without revealing them
    status          VARCHAR(10) NOT NULL CHECK (status IN ('ACTIVE', 'PREVIOUS', 'RETIRED')),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by      UUID,
    approved_by     UUID,
    retire_after    TIMESTAMPTZ
);
CREATE UNIQUE INDEX integration_secret_active_idx ON integration_secret (integration_key, env, name) WHERE status = 'ACTIVE';

CREATE TABLE integration_change (
    id              UUID PRIMARY KEY,
    integration_key VARCHAR(40) NOT NULL REFERENCES integration (key),
    env             VARCHAR(8)  NOT NULL CHECK (env IN ('SANDBOX', 'LIVE')),
    kind            VARCHAR(12) NOT NULL CHECK (kind IN ('SETTINGS', 'SECRET', 'ENABLE', 'ACTIVE_ENV')),
    summary         TEXT        NOT NULL,        -- what the approver sees; never holds a secret
    payload         TEXT        NOT NULL,        -- JSON; a secret value inside is AES-GCM encrypted
    status          VARCHAR(10) NOT NULL CHECK (status IN ('PENDING', 'APPLIED', 'REJECTED', 'CANCELLED', 'EXPIRED')),
    proposed_by     UUID        NOT NULL REFERENCES admin_user (id),
    proposed_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at      TIMESTAMPTZ NOT NULL,
    decided_by      UUID REFERENCES admin_user (id),
    decided_at      TIMESTAMPTZ,
    decision_note   VARCHAR(300)
);
CREATE INDEX integration_change_pending_idx ON integration_change (status, proposed_at);

-- ---------------------------------------------------------------- audit log
-- hash = sha256(prev_hash || row), so any edit or deletion breaks the chain (checked from the console).
CREATE TABLE admin_audit (
    seq          BIGSERIAL PRIMARY KEY,
    at           TIMESTAMPTZ NOT NULL,
    actor_id     UUID,
    actor_email  VARCHAR(120),
    action       VARCHAR(40)  NOT NULL,
    target       VARCHAR(120) NOT NULL,
    detail       TEXT         NOT NULL,
    ip           VARCHAR(64),
    prev_hash    VARCHAR(64)  NOT NULL,
    hash         VARCHAR(64)  NOT NULL
);
CREATE INDEX admin_audit_target_idx ON admin_audit (target, seq);

CREATE FUNCTION admin_audit_append_only() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'admin_audit is append-only';
END $$;
CREATE TRIGGER admin_audit_no_change BEFORE UPDATE OR DELETE ON admin_audit
    FOR EACH ROW EXECUTE FUNCTION admin_audit_append_only();

-- ---------------------------------------------------------------- call log
CREATE INDEX rail_tx_recent_idx ON rail_transaction (rail, created_at DESC);
