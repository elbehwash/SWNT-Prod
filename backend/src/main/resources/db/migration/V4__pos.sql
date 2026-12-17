-- Merchant point of sale and back office: menu, floor plan, staff, cashier sessions, orders, kitchen,
-- refunds, online ordering from the customer app, and an append-only audit log.
-- Covers test cases OL-02/03/08/09, PAY-02/03/07/08/09, ID-07, SYS-01/02/03/04.

-- ---------------------------------------------------------------- settings
CREATE TABLE pos_settings (
    merchant_id             UUID PRIMARY KEY REFERENCES merchant (id),
    prices_include_tax      BOOLEAN NOT NULL DEFAULT TRUE,
    tax_bps                 INTEGER NOT NULL DEFAULT 1400 CHECK (tax_bps BETWEEN 0 AND 5000),  -- VAT 14%
    service_bps             INTEGER NOT NULL DEFAULT 0 CHECK (service_bps BETWEEN 0 AND 3000),  -- dine-in service charge
    discount_approval_bps   INTEGER NOT NULL DEFAULT 1000,  -- discounts above this need a manager
    day_start_hour          INTEGER NOT NULL DEFAULT 4 CHECK (day_start_hour BETWEEN 0 AND 12),  -- SYS-04
    online_ordering         BOOLEAN NOT NULL DEFAULT FALSE,
    accept_minutes          INTEGER NOT NULL DEFAULT 5 CHECK (accept_minutes BETWEEN 1 AND 60),  -- OL-02
    -- {"0":["09:00","23:00"], ...}: ISO weekday (1 Monday .. 7 Sunday) to opening and closing time, Cairo time
    opening_hours           JSONB   NOT NULL DEFAULT '{}'::jsonb,
    receipt_header          VARCHAR(300),
    receipt_footer          VARCHAR(300),
    tax_registration_no     VARCHAR(40),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------- staff (ID-07)
CREATE TABLE pos_staff (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    name        VARCHAR(80) NOT NULL,
    role        VARCHAR(12) NOT NULL CHECK (role IN ('OWNER', 'MANAGER', 'CASHIER', 'WAITER', 'KITCHEN')),
    pin_hash    VARCHAR(200) NOT NULL,
    pin_failed  INTEGER NOT NULL DEFAULT 0,
    locked_until TIMESTAMPTZ,
    active      BOOLEAN NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX pos_staff_merchant_idx ON pos_staff (merchant_id);

-- ---------------------------------------------------------------- menu
CREATE TABLE pos_category (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    name        VARCHAR(80) NOT NULL,
    color       VARCHAR(9),
    sort        INTEGER NOT NULL DEFAULT 0,
    active      BOOLEAN NOT NULL DEFAULT TRUE
);
CREATE INDEX pos_category_merchant_idx ON pos_category (merchant_id);

-- options: variant and modifier groups, e.g.
-- [{"id":"size","name":"Size","min":1,"max":1,"options":[{"id":"s","name":"Small","price":0},{"id":"l","name":"Large","price":1500}]}]
CREATE TABLE pos_product (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    category_id UUID REFERENCES pos_category (id),
    name        VARCHAR(120) NOT NULL,
    description VARCHAR(400),
    price       BIGINT NOT NULL CHECK (price >= 0),
    sku         VARCHAR(40),
    barcode     VARCHAR(40),
    image_url   VARCHAR(400),
    options     JSONB NOT NULL DEFAULT '[]'::jsonb,
    station     VARCHAR(20) NOT NULL DEFAULT 'KITCHEN',   -- KITCHEN, BAR, NONE (not sent to a screen)
    available   BOOLEAN NOT NULL DEFAULT TRUE,             -- "sold out" switch
    online      BOOLEAN NOT NULL DEFAULT TRUE,             -- shown in the customer app
    track_stock BOOLEAN NOT NULL DEFAULT FALSE,
    stock_qty   INTEGER,
    sort        INTEGER NOT NULL DEFAULT 0,
    archived    BOOLEAN NOT NULL DEFAULT FALSE,            -- products are archived, never deleted (orders keep pointing at them)
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX pos_product_merchant_idx ON pos_product (merchant_id);

-- ---------------------------------------------------------------- floor plan
CREATE TABLE pos_floor (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    name        VARCHAR(60) NOT NULL,
    sort        INTEGER NOT NULL DEFAULT 0,
    active      BOOLEAN NOT NULL DEFAULT TRUE
);

CREATE TABLE pos_table (
    id          UUID PRIMARY KEY,
    floor_id    UUID NOT NULL REFERENCES pos_floor (id),
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    name        VARCHAR(20) NOT NULL,
    seats       INTEGER NOT NULL DEFAULT 4,
    shape       VARCHAR(8) NOT NULL DEFAULT 'SQUARE' CHECK (shape IN ('SQUARE', 'ROUND', 'WIDE')),
    x           INTEGER NOT NULL DEFAULT 0,   -- position on a 1000 x 600 grid
    y           INTEGER NOT NULL DEFAULT 0,
    qr_code     VARCHAR(16) NOT NULL UNIQUE,  -- printed on the table: swntq://table/<code>
    active      BOOLEAN NOT NULL DEFAULT TRUE
);
CREATE INDEX pos_table_merchant_idx ON pos_table (merchant_id);

-- ---------------------------------------------------------------- cashier sessions (PAY-02, PAY-07, SYS-04)
CREATE TABLE pos_session (
    id              UUID PRIMARY KEY,
    merchant_id     UUID NOT NULL REFERENCES merchant (id),
    staff_id        UUID NOT NULL REFERENCES pos_staff (id),
    number          INTEGER NOT NULL,
    business_date   DATE NOT NULL,
    status          VARCHAR(8) NOT NULL CHECK (status IN ('OPEN', 'CLOSED')),
    opening_cash    BIGINT NOT NULL,
    expected_cash   BIGINT,
    counted_cash    BIGINT,
    close_note      VARCHAR(300),
    opened_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    closed_at       TIMESTAMPTZ,
    closed_by       UUID REFERENCES pos_staff (id),
    UNIQUE (merchant_id, number)
);
-- One open drawer per cashier at a time.
CREATE UNIQUE INDEX pos_session_open_idx ON pos_session (staff_id) WHERE status = 'OPEN';

CREATE TABLE pos_cash_move (
    id          UUID PRIMARY KEY,
    session_id  UUID NOT NULL REFERENCES pos_session (id),
    kind        VARCHAR(4) NOT NULL CHECK (kind IN ('IN', 'OUT')),
    amount      BIGINT NOT NULL CHECK (amount > 0),
    reason      VARCHAR(200) NOT NULL,
    staff_id    UUID NOT NULL REFERENCES pos_staff (id),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------- orders
-- Gapless receipt numbers per merchant (SYS-03): one counter row, taken FOR UPDATE inside the paying transaction.
CREATE TABLE pos_counter (
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    name        VARCHAR(16) NOT NULL,   -- RECEIPT, CREDIT_NOTE, SESSION, ORDER
    value       BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (merchant_id, name)
);

CREATE TABLE pos_order (
    id              UUID PRIMARY KEY,     -- chosen by the device, so an offline device can create orders (SYS-01)
    merchant_id     UUID NOT NULL REFERENCES merchant (id),
    number          INTEGER NOT NULL,     -- short order number for the kitchen and the customer
    channel         VARCHAR(8) NOT NULL CHECK (channel IN ('POS', 'ONLINE')),
    service         VARCHAR(10) NOT NULL CHECK (service IN ('DINE_IN', 'TAKEAWAY')),
    status          VARCHAR(12) NOT NULL CHECK (status IN (
                        'DRAFT',       -- POS order being taken
                        'PLACED',      -- online order waiting for the customer's payment
                        'SUBMITTED',   -- online order paid, waiting for the merchant to accept
                        'OPEN',        -- accepted / in progress, not fully paid
                        'PAID',        -- fully paid, receipt issued
                        'REJECTED', 'EXPIRED', 'CANCELLED')),
    table_id        UUID REFERENCES pos_table (id),
    guests          INTEGER,
    session_id      UUID REFERENCES pos_session (id),
    staff_id        UUID REFERENCES pos_staff (id),
    customer_id     UUID REFERENCES app_user (id),
    customer_name   VARCHAR(120),
    note            VARCHAR(300),
    discount_bps    INTEGER NOT NULL DEFAULT 0 CHECK (discount_bps BETWEEN 0 AND 10000),
    subtotal        BIGINT NOT NULL DEFAULT 0,
    discount        BIGINT NOT NULL DEFAULT 0,
    service_charge  BIGINT NOT NULL DEFAULT 0,
    tax             BIGINT NOT NULL DEFAULT 0,
    total           BIGINT NOT NULL DEFAULT 0,
    paid            BIGINT NOT NULL DEFAULT 0,
    refunded        BIGINT NOT NULL DEFAULT 0,
    receipt_no      BIGINT,
    business_date   DATE,
    kitchen_status  VARCHAR(10),          -- summary of its tickets: NEW, PREPARING, READY, DONE
    accept_by       TIMESTAMPTZ,          -- online: the merchant must accept before this
    split_from      UUID REFERENCES pos_order (id),
    intent_id       UUID REFERENCES payment_intent (id),   -- online: what the customer pays
    version         INTEGER NOT NULL DEFAULT 0,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    paid_at         TIMESTAMPTZ,
    UNIQUE (merchant_id, receipt_no)
);
CREATE INDEX pos_order_merchant_idx ON pos_order (merchant_id, created_at DESC);
CREATE INDEX pos_order_table_idx ON pos_order (table_id) WHERE status IN ('DRAFT', 'OPEN', 'SUBMITTED');
CREATE INDEX pos_order_customer_idx ON pos_order (customer_id, created_at DESC);
CREATE INDEX pos_order_accept_idx ON pos_order (accept_by) WHERE status = 'SUBMITTED';

CREATE TABLE pos_kitchen_ticket (
    id          UUID PRIMARY KEY,
    order_id    UUID NOT NULL REFERENCES pos_order (id),
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    seq         INTEGER NOT NULL,            -- 1st, 2nd... round sent for this order
    station     VARCHAR(20) NOT NULL,
    status      VARCHAR(10) NOT NULL CHECK (status IN ('NEW', 'PREPARING', 'READY', 'DONE', 'VOID')),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX pos_ticket_open_idx ON pos_kitchen_ticket (merchant_id, status) WHERE status IN ('NEW', 'PREPARING', 'READY');

CREATE TABLE pos_order_line (
    id              UUID PRIMARY KEY,        -- chosen by the device
    order_id        UUID NOT NULL REFERENCES pos_order (id),
    product_id      UUID NOT NULL REFERENCES pos_product (id),
    name            VARCHAR(160) NOT NULL,   -- snapshot at the time of sale
    qty             INTEGER NOT NULL CHECK (qty > 0),
    unit_price      BIGINT NOT NULL,         -- product price + chosen options
    options         JSONB NOT NULL DEFAULT '[]'::jsonb,  -- [{"group":"Size","name":"Large","price":1500}]
    note            VARCHAR(200),
    discount_bps    INTEGER NOT NULL DEFAULT 0 CHECK (discount_bps BETWEEN 0 AND 10000),
    total           BIGINT NOT NULL,         -- after line discount, before order discount
    sent_qty        INTEGER NOT NULL DEFAULT 0,   -- how many already went to the kitchen
    refunded_qty    INTEGER NOT NULL DEFAULT 0,
    station         VARCHAR(20) NOT NULL,
    sort            INTEGER NOT NULL DEFAULT 0,
    voided          BOOLEAN NOT NULL DEFAULT FALSE,
    void_reason     VARCHAR(200)
);
CREATE INDEX pos_order_line_order_idx ON pos_order_line (order_id);

CREATE TABLE pos_ticket_line (
    ticket_id   UUID NOT NULL REFERENCES pos_kitchen_ticket (id),
    line_id     UUID NOT NULL REFERENCES pos_order_line (id),
    qty         INTEGER NOT NULL,            -- negative: a void sent to the kitchen
    PRIMARY KEY (ticket_id, line_id)
);

-- PAY-03: every payment is tied to the order, the session and the staff member who took it.
CREATE TABLE pos_payment (
    id          UUID PRIMARY KEY,            -- chosen by the device: retries never record twice
    order_id    UUID NOT NULL REFERENCES pos_order (id),
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    method      VARCHAR(8) NOT NULL CHECK (method IN ('CASH', 'SWNTQ')),
    amount      BIGINT NOT NULL CHECK (amount > 0),
    tendered    BIGINT,                      -- cash handed over
    change_due  BIGINT,
    session_id  UUID REFERENCES pos_session (id),
    staff_id    UUID REFERENCES pos_staff (id),
    intent_id   UUID UNIQUE REFERENCES payment_intent (id),
    payment_id  UUID UNIQUE REFERENCES payment (id),       -- the SWNTQ wallet payment
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX pos_payment_order_idx ON pos_payment (order_id);
CREATE INDEX pos_payment_session_idx ON pos_payment (session_id);

ALTER TABLE payment_intent ADD COLUMN order_id UUID REFERENCES pos_order (id);
ALTER TABLE payment_intent ADD COLUMN session_id UUID REFERENCES pos_session (id);
ALTER TABLE payment_intent ADD COLUMN staff_id UUID REFERENCES pos_staff (id);

-- PAY-08: refunds are new records, never edits.
CREATE TABLE pos_refund (
    id              UUID PRIMARY KEY,
    order_id        UUID NOT NULL REFERENCES pos_order (id),
    merchant_id     UUID NOT NULL REFERENCES merchant (id),
    credit_note_no  BIGINT NOT NULL,
    method          VARCHAR(8) NOT NULL CHECK (method IN ('CASH', 'SWNTQ')),
    amount          BIGINT NOT NULL CHECK (amount > 0),
    lines           JSONB NOT NULL DEFAULT '[]'::jsonb,   -- [{"lineId":..., "qty":1, "amount":...}]
    reason          VARCHAR(200) NOT NULL,
    session_id      UUID REFERENCES pos_session (id),
    staff_id        UUID REFERENCES pos_staff (id),
    approved_by     UUID REFERENCES pos_staff (id),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (merchant_id, credit_note_no)
);

-- SWNTQ wallet refunds: money back to the customer's wallet, taken from the merchant's balance.
-- Unsettled refunds reduce the next settlement (see SettlementService).
CREATE TABLE payment_refund (
    id              UUID PRIMARY KEY,
    payment_id      UUID NOT NULL REFERENCES payment (id),
    merchant_id     UUID NOT NULL REFERENCES merchant (id),
    payer_id        UUID NOT NULL REFERENCES app_user (id),
    amount          BIGINT NOT NULL CHECK (amount > 0),
    fee_returned    BIGINT NOT NULL,
    from_account    VARCHAR(20) NOT NULL CHECK (from_account IN ('MERCHANT_PENDING', 'MERCHANT_AVAILABLE')),
    journal_entry_id UUID NOT NULL REFERENCES journal_entry (id),
    business_date   DATE NOT NULL,
    settled_on      DATE,
    reason          VARCHAR(200),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX payment_refund_payment_idx ON payment_refund (payment_id);

-- ---------------------------------------------------------------- audit (SYS-02)
-- Append-only and hash-chained per merchant: each row's hash covers the previous row's hash, so a removed or
-- altered row breaks the chain. Database triggers refuse UPDATE and DELETE.
CREATE TABLE pos_audit (
    id          BIGSERIAL PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    staff_id    UUID,
    staff_name  VARCHAR(80),
    action      VARCHAR(40) NOT NULL,
    entity      VARCHAR(20) NOT NULL,
    entity_id   VARCHAR(64),
    data        JSONB NOT NULL DEFAULT '{}'::jsonb,
    prev_hash   VARCHAR(64) NOT NULL,
    hash        VARCHAR(64) NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX pos_audit_merchant_idx ON pos_audit (merchant_id, id DESC);

CREATE FUNCTION forbid_audit_change() RETURNS trigger AS $$
BEGIN
    RAISE EXCEPTION 'audit rows are append-only (% on %)', TG_OP, TG_TABLE_NAME;
END;
$$ LANGUAGE plpgsql;
CREATE TRIGGER pos_audit_append_only BEFORE UPDATE OR DELETE ON pos_audit
    FOR EACH ROW EXECUTE FUNCTION forbid_audit_change();
