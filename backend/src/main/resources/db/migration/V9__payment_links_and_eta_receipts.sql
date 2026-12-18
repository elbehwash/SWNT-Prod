-- Payment links: a payment request the merchant shares by WhatsApp, SMS or e-mail. Same row as an in-store QR request,
-- with a short unguessable code and a longer life. Paid exactly once, from the customer's Egypt Post account.
ALTER TABLE payment_intent ADD COLUMN kind VARCHAR(8) NOT NULL DEFAULT 'QR' CHECK (kind IN ('QR', 'LINK'));
ALTER TABLE payment_intent ADD COLUMN link_code VARCHAR(24) UNIQUE;
ALTER TABLE payment_intent ADD COLUMN customer_phone VARCHAR(20);
ALTER TABLE payment_intent ADD CONSTRAINT payment_link_code CHECK (kind = 'QR' OR link_code IS NOT NULL);
CREATE INDEX payment_link_merchant_idx ON payment_intent (merchant_id, created_at DESC) WHERE kind = 'LINK';

-- ETA e-receipts (B2C). Each merchant issues its own receipts under its own tax registration and registered POS.
CREATE TABLE merchant_eta_profile (
    merchant_id        UUID PRIMARY KEY REFERENCES merchant (id),
    enabled            BOOLEAN NOT NULL DEFAULT FALSE,
    rin                VARCHAR(30) NOT NULL,
    trade_name         VARCHAR(200) NOT NULL,
    branch_code        VARCHAR(50) NOT NULL DEFAULT '0',
    governate          VARCHAR(100) NOT NULL,
    region_city        VARCHAR(100) NOT NULL,
    street             VARCHAR(200) NOT NULL,
    building_number    VARCHAR(100) NOT NULL,
    activity_code      VARCHAR(10) NOT NULL,
    device_serial      VARCHAR(100) NOT NULL,
    os_version         VARCHAR(50) NOT NULL DEFAULT 'Android',
    item_type          VARCHAR(4) NOT NULL DEFAULT 'EGS' CHECK (item_type IN ('EGS', 'GS1')),
    default_item_code  VARCHAR(100) NOT NULL,
    client_id          VARCHAR(200),
    client_secret_enc  TEXT,
    pre_shared_key_enc TEXT,
    last_uuid          VARCHAR(64),      -- head of this POS's receipt chain
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE pos_product ADD COLUMN eta_item_code VARCHAR(100);

-- One row per receipt. Receipts from one POS form a chain (each UUID covers the previous one), so they are built
-- one at a time per merchant, in order, and a built receipt is resent unchanged until ETA answers.
CREATE TABLE eta_receipt (
    id              UUID PRIMARY KEY,
    merchant_id     UUID NOT NULL REFERENCES merchant (id),
    order_id        UUID NOT NULL REFERENCES pos_order (id),
    refund_id       UUID UNIQUE,
    kind            VARCHAR(6) NOT NULL CHECK (kind IN ('SALE', 'RETURN')),
    receipt_number  VARCHAR(50) NOT NULL,
    status          VARCHAR(10) NOT NULL DEFAULT 'QUEUED'
                    CHECK (status IN ('QUEUED', 'BUILT', 'SUBMITTED', 'VALID', 'INVALID', 'SKIPPED')),
    uuid            VARCHAR(64) UNIQUE,
    previous_uuid   VARCHAR(64),
    issued_at       TIMESTAMPTZ,
    body            TEXT,             -- the exact JSON sent, resent byte for byte
    total           NUMERIC(18, 5),
    submission_uuid VARCHAR(100),
    long_id         VARCHAR(200),
    error           TEXT,
    attempts        INTEGER NOT NULL DEFAULT 0,
    next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (merchant_id, kind, receipt_number)
);
CREATE UNIQUE INDEX eta_receipt_sale_once ON eta_receipt (order_id) WHERE kind = 'SALE';
CREATE INDEX eta_receipt_work_idx ON eta_receipt (status, next_attempt_at) WHERE status IN ('QUEUED', 'BUILT', 'SUBMITTED');
CREATE INDEX eta_receipt_merchant_idx ON eta_receipt (merchant_id, created_at DESC);
