-- Aligns the model with the signed Egypt Post contract (11 Feb 2024) and Annex 2 (11 Feb 2026):
--  * no fee split: SWNTQ keeps its merchant fee and pays Egypt Post a fee per transaction;
--  * cash top-ups are collected at post offices and confirmed to SWNTQ by Egypt Post;
--  * in-app payments can debit the customer's Egypt Post current account under a signed debit mandate;
--  * Egypt Post settles net collections to SWNTQ's bank one working day later (Fri, Sat, holidays excluded).

-- ---------------------------------------------------------------- identity: national ID for post-office lookup
ALTER TABLE app_user ADD COLUMN national_id_hash VARCHAR(64);   -- keyed HMAC, for lookup without storing the ID in clear
ALTER TABLE app_user ADD COLUMN national_id_enc  TEXT;          -- AES-GCM encrypted value
CREATE UNIQUE INDEX app_user_national_id_role_idx ON app_user (national_id_hash, role) WHERE national_id_hash IS NOT NULL;

-- Egypt Post current account + debit mandate, for customers (in-app debits) and merchants (payouts).
CREATE TABLE egypt_post_link (
    owner_type      VARCHAR(16) NOT NULL CHECK (owner_type IN ('CUSTOMER', 'MERCHANT')),
    owner_id        UUID        NOT NULL,
    account_ref     VARCHAR(64) NOT NULL,
    account_masked  VARCHAR(32) NOT NULL,
    mandate_status  VARCHAR(16) NOT NULL CHECK (mandate_status IN ('PENDING', 'ACTIVE', 'REJECTED', 'REVOKED')),
    mandate_ref     VARCHAR(64),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (owner_type, owner_id)
);

-- ---------------------------------------------------------------- ledger accounts
-- f001 becomes SWNTQ's own account at Egypt Post (receives in-app debits, pays merchants).
UPDATE ledger_account SET type = 'EGYPT_POST_ACCOUNT' WHERE id = '00000000-0000-0000-0000-00000000f001';
-- f002 FEE_REVENUE and f004 EGYPT_POST_PAYABLE belonged to the old 50/50 split and are retired (kept for history).
INSERT INTO ledger_account (id, owner_type, owner_id, type, normal_side, lazy_balance) VALUES
    ('00000000-0000-0000-0000-00000000f005', 'PLATFORM', NULL, 'EGYPT_POST_IN_TRANSIT', 'DEBIT', TRUE),  -- cash collected, due to SWNTQ's bank T+1
    ('00000000-0000-0000-0000-00000000f006', 'PLATFORM', NULL, 'SWNTQ_BANK',            'DEBIT', TRUE),  -- SWNTQ's bank account
    ('00000000-0000-0000-0000-00000000f007', 'PLATFORM', NULL, 'EGYPT_POST_FEES',       'DEBIT', TRUE);  -- fees SWNTQ pays Egypt Post (expense)

-- ---------------------------------------------------------------- versioned fee rules
-- fee = clamp(amount * rate_bps / 10000 + fixed_amount, min_amount, max_amount), then + tax_bps on the fee.
-- A new price is a new row with a later effective_from; old rows stay so past transactions can be explained.
CREATE TABLE fee_rule (
    id              UUID PRIMARY KEY,
    code            VARCHAR(40)   NOT NULL,
    rate_bps        NUMERIC(10,4) NOT NULL DEFAULT 0,
    fixed_amount    BIGINT        NOT NULL DEFAULT 0,
    min_amount      BIGINT,
    max_amount      BIGINT,
    tax_bps         NUMERIC(10,4) NOT NULL DEFAULT 0,
    effective_from  TIMESTAMPTZ   NOT NULL,
    note            VARCHAR(200),
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    UNIQUE (code, effective_from)
);

INSERT INTO fee_rule (id, code, rate_bps, fixed_amount, min_amount, tax_bps, effective_from, note) VALUES
    (gen_random_uuid(), 'EGYPT_POST_CASH_COLLECTION', 7, 100, 600, 0, '2024-02-11 00:00+02',
     'Contract 11 Feb 2024: 0.07% + EGP 1, min EGP 6, taxes extra (tax rate to confirm)'),
    (gen_random_uuid(), 'EGYPT_POST_IN_APP_DEBIT',   0, 0,   NULL, 0, '2026-02-11 00:00+02',
     'Annex 2 sets no fee for in-app debits; update when agreed'),
    (gen_random_uuid(), 'MERCHANT_FEE',             150, 0,   NULL, 0, '2024-02-11 00:00+02',
     'SWNTQ merchant fee 1.5%, placeholder');

-- Merchant fee becomes an optional per-merchant override of MERCHANT_FEE.
ALTER TABLE merchant ALTER COLUMN fee_bps DROP NOT NULL;
ALTER TABLE merchant ALTER COLUMN fee_bps DROP DEFAULT;
UPDATE merchant SET fee_bps = NULL;

-- ---------------------------------------------------------------- working-day calendar
CREATE TABLE business_holiday (
    day   DATE PRIMARY KEY,
    name  VARCHAR(80) NOT NULL
);
-- Fixed-date official holidays only. Islamic holidays move every year and are added by operations
-- (POST /v1/admin/calendar/holidays) once the government announces them.
INSERT INTO business_holiday (day, name) VALUES
    ('2027-01-07', 'Coptic Christmas'), ('2027-01-25', 'Revolution Day (25 January)'),
    ('2027-04-25', 'Sinai Liberation Day'), ('2027-05-01', 'Labour Day'),
    ('2027-06-30', 'June 30 Revolution'), ('2027-07-23', 'Revolution Day (23 July)'),
    ('2027-10-06', 'Armed Forces Day');

-- ---------------------------------------------------------------- cash top-ups at post offices (inbound from Egypt Post)
DROP TABLE topup;
CREATE TABLE cash_collection (
    id                UUID PRIMARY KEY,
    ep_collection_ref VARCHAR(64) NOT NULL UNIQUE,   -- Egypt Post's id; makes confirmation idempotent
    user_id           UUID        NOT NULL REFERENCES app_user (id),
    amount            BIGINT      NOT NULL CHECK (amount > 0),
    ep_fee            BIGINT      NOT NULL,
    branch_code       VARCHAR(20),
    collected_at      TIMESTAMPTZ NOT NULL,
    business_date     DATE        NOT NULL,
    journal_entry_id  UUID        NOT NULL REFERENCES journal_entry (id),
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX cash_collection_date_idx ON cash_collection (business_date);

-- ---------------------------------------------------------------- payments: funding source and Egypt Post debit
ALTER TABLE payment ADD COLUMN source        VARCHAR(20) NOT NULL DEFAULT 'WALLET'
    CHECK (source IN ('WALLET', 'EGYPT_POST_ACCOUNT'));
ALTER TABLE payment ADD COLUMN ep_debit_ref  VARCHAR(64);
ALTER TABLE payment ADD COLUMN ep_fee        BIGINT NOT NULL DEFAULT 0;
ALTER TABLE payment ADD COLUMN business_date DATE;
UPDATE payment SET business_date = (created_at AT TIME ZONE 'Africa/Cairo')::date;
ALTER TABLE payment ALTER COLUMN business_date SET NOT NULL;
CREATE INDEX payment_business_date_idx ON payment (business_date, merchant_id);

-- ---------------------------------------------------------------- daily settlement report to Egypt Post
CREATE TABLE settlement_report (
    business_date       DATE PRIMARY KEY,
    cash_count          INTEGER NOT NULL,
    cash_amount         BIGINT  NOT NULL,
    cash_fees           BIGINT  NOT NULL,
    debit_count         INTEGER NOT NULL,
    debit_amount        BIGINT  NOT NULL,
    debit_fees          BIGINT  NOT NULL,
    expected_net_to_bank BIGINT NOT NULL,       -- cash collections minus Egypt Post fees
    expected_value_date DATE    NOT NULL,       -- next working day
    content             TEXT    NOT NULL,       -- CSV sent to Egypt Post
    generated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    submitted_at        TIMESTAMPTZ,
    submit_status       VARCHAR(16) NOT NULL DEFAULT 'PENDING'
);

-- Merchant payouts now go to the merchant's Egypt Post account.
ALTER TABLE merchant_payout ADD COLUMN destination VARCHAR(64);

-- ---------------------------------------------------------------- reconciliation exception queue
ALTER TABLE reconciliation_exception ADD COLUMN amount_ours     BIGINT;
ALTER TABLE reconciliation_exception ADD COLUMN amount_theirs   BIGINT;
ALTER TABLE reconciliation_exception ADD COLUMN disputed_amount BIGINT;
ALTER TABLE reconciliation_exception ADD COLUMN due_date        DATE;      -- contract: settle within 3 working days
ALTER TABLE reconciliation_exception ADD COLUMN status VARCHAR(16) NOT NULL DEFAULT 'OPEN'
    CHECK (status IN ('OPEN', 'RESOLVED', 'WRITTEN_OFF'));
ALTER TABLE reconciliation_exception ADD COLUMN resolution  VARCHAR(200);
ALTER TABLE reconciliation_exception ADD COLUMN resolved_at TIMESTAMPTZ;
ALTER TABLE reconciliation_exception DROP COLUMN resolved;

-- ---------------------------------------------------------------- treasury alerts (prefunding)
CREATE TABLE treasury_alert (
    id           UUID PRIMARY KEY,
    kind         VARCHAR(40) NOT NULL,
    detail       TEXT        NOT NULL,
    required     BIGINT,
    available    BIGINT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    acknowledged BOOLEAN     NOT NULL DEFAULT FALSE
);
