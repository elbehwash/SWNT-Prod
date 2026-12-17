-- SWNTQ initial schema.
-- Money is stored in piastres (1 EGP = 100 piastres) as BIGINT. Never use floating point for money.

CREATE TABLE app_user (
    id              UUID PRIMARY KEY,
    phone           VARCHAR(20)  NOT NULL,
    full_name       VARCHAR(120),
    role            VARCHAR(16)  NOT NULL CHECK (role IN ('CUSTOMER', 'MERCHANT', 'ADMIN')),
    kyc_tier        SMALLINT     NOT NULL DEFAULT 1,
    pin_hash        VARCHAR(255),
    pin_failed      SMALLINT     NOT NULL DEFAULT 0,
    pin_locked_until TIMESTAMPTZ,
    external_wallet_ref VARCHAR(64),
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT now(),
    UNIQUE (phone, role)
);

CREATE TABLE otp_challenge (
    phone       VARCHAR(20) PRIMARY KEY,
    code_hash   VARCHAR(255) NOT NULL,
    attempts    SMALLINT     NOT NULL DEFAULT 0,
    expires_at  TIMESTAMPTZ  NOT NULL
);

CREATE TABLE device (
    id          UUID PRIMARY KEY,
    user_id     UUID NOT NULL REFERENCES app_user (id),
    name        VARCHAR(80),
    public_key  TEXT NOT NULL,           -- X.509 SubjectPublicKeyInfo, base64, EC P-256
    active      BOOLEAN NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX device_user_idx ON device (user_id);

CREATE TABLE refresh_token (
    token_hash  VARCHAR(64) PRIMARY KEY,
    user_id     UUID NOT NULL REFERENCES app_user (id),
    device_id   UUID NOT NULL REFERENCES device (id),
    expires_at  TIMESTAMPTZ NOT NULL,
    revoked     BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE merchant (
    id          UUID PRIMARY KEY,
    owner_id    UUID NOT NULL UNIQUE REFERENCES app_user (id),
    name        VARCHAR(120) NOT NULL,
    category    VARCHAR(40)  NOT NULL,
    static_qr_code VARCHAR(32) NOT NULL UNIQUE,
    fee_bps     INTEGER NOT NULL DEFAULT 150,   -- merchant discount rate in basis points (150 = 1.5%)
    payout_iban VARCHAR(40),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------- ledger
-- normal_side: DEBIT accounts (assets) grow with debits; CREDIT accounts (liabilities, revenue) grow with credits.
CREATE TABLE ledger_account (
    id          UUID PRIMARY KEY,
    owner_type  VARCHAR(16) NOT NULL CHECK (owner_type IN ('CUSTOMER', 'MERCHANT', 'PLATFORM')),
    owner_id    UUID,
    type        VARCHAR(32) NOT NULL,
    normal_side VARCHAR(6)  NOT NULL CHECK (normal_side IN ('DEBIT', 'CREDIT')),
    currency    CHAR(3)     NOT NULL DEFAULT 'EGP',
    balance     BIGINT      NOT NULL DEFAULT 0,
    allow_negative BOOLEAN  NOT NULL DEFAULT FALSE,
    -- Hot platform accounts (touched by every payment) do not keep a running balance row,
    -- so they never become a lock bottleneck. Their balance is the sum of their postings.
    lazy_balance BOOLEAN    NOT NULL DEFAULT FALSE,
    version     BIGINT      NOT NULL DEFAULT 0,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT balance_non_negative CHECK (allow_negative OR balance >= 0)
);
CREATE UNIQUE INDEX ledger_account_owner_type_idx ON ledger_account (owner_type, COALESCE(owner_id, '00000000-0000-0000-0000-000000000000'::uuid), type);

CREATE TABLE journal_entry (
    id              UUID PRIMARY KEY,
    type            VARCHAR(24) NOT NULL,
    idempotency_key VARCHAR(100) NOT NULL UNIQUE,
    reference       VARCHAR(100),
    description     VARCHAR(200),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE posting (
    id            BIGSERIAL PRIMARY KEY,
    entry_id      UUID   NOT NULL REFERENCES journal_entry (id),
    account_id    UUID   NOT NULL REFERENCES ledger_account (id),
    direction     VARCHAR(6) NOT NULL CHECK (direction IN ('DEBIT', 'CREDIT')),
    amount        BIGINT NOT NULL CHECK (amount > 0),
    balance_after BIGINT              -- NULL for lazy-balance accounts
);
CREATE INDEX posting_account_idx ON posting (account_id, id DESC);
CREATE INDEX posting_entry_idx ON posting (entry_id);

-- Ledger rows can never be changed or removed: corrections are new reversal entries.
CREATE FUNCTION forbid_change() RETURNS trigger AS $$
BEGIN
    RAISE EXCEPTION 'ledger rows are append-only (% on %)', TG_OP, TG_TABLE_NAME;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER journal_entry_append_only BEFORE UPDATE OR DELETE ON journal_entry
    FOR EACH ROW EXECUTE FUNCTION forbid_change();
CREATE TRIGGER posting_append_only BEFORE UPDATE OR DELETE ON posting
    FOR EACH ROW EXECUTE FUNCTION forbid_change();

-- ---------------------------------------------------------------- payments
CREATE TABLE payment_intent (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    amount      BIGINT NOT NULL CHECK (amount > 0),
    note        VARCHAR(140),
    status      VARCHAR(12) NOT NULL CHECK (status IN ('CREATED', 'PAID', 'EXPIRED', 'CANCELLED')),
    created_by  UUID NOT NULL REFERENCES app_user (id),
    expires_at  TIMESTAMPTZ NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX payment_intent_merchant_idx ON payment_intent (merchant_id, created_at DESC);

CREATE TABLE payment (
    id               UUID PRIMARY KEY,
    intent_id        UUID UNIQUE REFERENCES payment_intent (id),
    payer_id         UUID NOT NULL REFERENCES app_user (id),
    merchant_id      UUID NOT NULL REFERENCES merchant (id),
    amount           BIGINT NOT NULL,
    fee              BIGINT NOT NULL,
    status           VARCHAR(12) NOT NULL,
    journal_entry_id UUID NOT NULL REFERENCES journal_entry (id),
    settled_on       DATE,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX payment_merchant_idx ON payment (merchant_id, created_at DESC);
CREATE INDEX payment_payer_idx ON payment (payer_id, created_at DESC);

CREATE TABLE topup (
    id               UUID PRIMARY KEY,
    user_id          UUID NOT NULL REFERENCES app_user (id),
    amount           BIGINT NOT NULL CHECK (amount > 0),
    method           VARCHAR(20) NOT NULL,
    status           VARCHAR(12) NOT NULL CHECK (status IN ('PENDING', 'COMPLETED', 'FAILED')),
    idempotency_key  VARCHAR(100) NOT NULL,
    external_ref     VARCHAR(64),
    journal_entry_id UUID REFERENCES journal_entry (id),
    failure_reason   VARCHAR(200),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (user_id, idempotency_key)
);

-- ---------------------------------------------------------------- rails (Egypt Post) audit
CREATE TABLE rail_transaction (
    id              UUID PRIMARY KEY,
    rail            VARCHAR(20) NOT NULL,
    operation       VARCHAR(30) NOT NULL,
    idempotency_key VARCHAR(100) NOT NULL,
    status          VARCHAR(12) NOT NULL,
    external_ref    VARCHAR(64),
    amount          BIGINT,
    request         TEXT,
    response        TEXT,
    duration_ms     INTEGER,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX rail_tx_key_idx ON rail_transaction (rail, idempotency_key);

-- ---------------------------------------------------------------- settlement
CREATE TABLE settlement_batch (
    id              UUID PRIMARY KEY,
    business_date   DATE NOT NULL UNIQUE,
    status          VARCHAR(16) NOT NULL,
    payments_count  INTEGER NOT NULL DEFAULT 0,
    gross_amount    BIGINT NOT NULL DEFAULT 0,
    fee_amount      BIGINT NOT NULL DEFAULT 0,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE merchant_payout (
    id              UUID PRIMARY KEY,
    batch_id        UUID NOT NULL REFERENCES settlement_batch (id),
    merchant_id     UUID NOT NULL REFERENCES merchant (id),
    amount          BIGINT NOT NULL,
    status          VARCHAR(12) NOT NULL,
    external_ref    VARCHAR(64),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (batch_id, merchant_id)
);

CREATE TABLE reconciliation_exception (
    id            UUID PRIMARY KEY,
    business_date DATE NOT NULL,
    kind          VARCHAR(40) NOT NULL,
    detail        TEXT NOT NULL,
    resolved      BOOLEAN NOT NULL DEFAULT FALSE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------- outbox for events (notifications, analytics)
CREATE TABLE outbox_event (
    id          BIGSERIAL PRIMARY KEY,
    topic       VARCHAR(40) NOT NULL,
    key         VARCHAR(64) NOT NULL,
    payload     TEXT NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    published_at TIMESTAMPTZ
);
CREATE INDEX outbox_unpublished_idx ON outbox_event (id) WHERE published_at IS NULL;
