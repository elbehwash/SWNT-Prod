-- One POS for every business type in the merchant list: restaurant, café, grocery, pharmacy, retail, services, other.
-- The business type picks the register layout and the sample catalog; each feature below can be used by any type.

-- ---------------------------------------------------------------- settings
ALTER TABLE pos_settings ADD COLUMN business_type    VARCHAR(12) NOT NULL DEFAULT 'RESTAURANT'
    CHECK (business_type IN ('RESTAURANT', 'CAFE', 'GROCERY', 'PHARMACY', 'RETAIL', 'SERVICES', 'OTHER'));
ALTER TABLE pos_settings ADD COLUMN use_tables       BOOLEAN NOT NULL DEFAULT TRUE;   -- floor plan and dine-in
ALTER TABLE pos_settings ADD COLUMN use_kitchen      BOOLEAN NOT NULL DEFAULT TRUE;   -- kitchen and bar screens
ALTER TABLE pos_settings ADD COLUMN use_appointments BOOLEAN NOT NULL DEFAULT FALSE;  -- calendar and booking in the app
ALTER TABLE pos_settings ADD COLUMN slot_minutes     INTEGER NOT NULL DEFAULT 30 CHECK (slot_minutes IN (10, 15, 20, 30, 60));
ALTER TABLE pos_settings ADD COLUMN expiry_warn_days INTEGER NOT NULL DEFAULT 60 CHECK (expiry_warn_days BETWEEN 1 AND 365);

UPDATE pos_settings s SET business_type = m.category,
    use_tables = m.category = 'RESTAURANT',
    use_kitchen = m.category IN ('RESTAURANT', 'CAFE'),
    use_appointments = m.category = 'SERVICES'
FROM merchant m WHERE m.id = s.merchant_id;

-- ---------------------------------------------------------------- products
-- kind: GOOD or SERVICE (a service has a duration and can be booked).
-- unit: EACH, or KG for goods sold by weight: then quantities (order lines, stock) are in grams and price is per kg.
-- variants: stock and barcode per combination of variant choices (retail size and colour), e.g.
--   [{"key":"size:m,colour:black","barcode":"6221234567890","stock":12}]
-- An option choice may carry "units": how many stock units it takes (pharmacy: a box = 3 strips).
ALTER TABLE pos_product ADD COLUMN kind               VARCHAR(8) NOT NULL DEFAULT 'GOOD' CHECK (kind IN ('GOOD', 'SERVICE'));
ALTER TABLE pos_product ADD COLUMN unit               VARCHAR(4) NOT NULL DEFAULT 'EACH' CHECK (unit IN ('EACH', 'KG'));
ALTER TABLE pos_product ADD COLUMN variants           JSONB NOT NULL DEFAULT '[]'::jsonb;
ALTER TABLE pos_product ADD COLUMN track_batches      BOOLEAN NOT NULL DEFAULT FALSE;  -- batch number and expiry, sold oldest expiry first
ALTER TABLE pos_product ADD COLUMN needs_prescription BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE pos_product ADD COLUMN reorder_level      INTEGER;                         -- low-stock alert at or below this
ALTER TABLE pos_product ADD COLUMN duration_minutes   INTEGER CHECK (duration_minutes BETWEEN 5 AND 600);
CREATE INDEX pos_product_barcode_idx ON pos_product (merchant_id, barcode) WHERE barcode IS NOT NULL;

-- ---------------------------------------------------------------- order lines
ALTER TABLE pos_order_line ADD COLUMN unit        VARCHAR(4) NOT NULL DEFAULT 'EACH';
ALTER TABLE pos_order_line ADD COLUMN stock_key   VARCHAR(200) NOT NULL DEFAULT '';   -- the variant combination that holds the stock
ALTER TABLE pos_order_line ADD COLUMN stock_units INTEGER NOT NULL DEFAULT 1;         -- stock units per quantity (box = 3 strips)
ALTER TABLE pos_order_line ADD COLUMN rx_ref      VARCHAR(120);                       -- prescription reference for prescription items

-- ---------------------------------------------------------------- stock
CREATE TABLE pos_stock_batch (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    product_id  UUID NOT NULL REFERENCES pos_product (id),
    batch_no    VARCHAR(40) NOT NULL,
    expires_on  DATE NOT NULL,
    qty         INTEGER NOT NULL CHECK (qty >= 0),
    received_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX pos_stock_batch_product_idx ON pos_stock_batch (product_id, expires_on) WHERE qty > 0;

-- Every stock change: receiving, sales, refunds, counts. Append-only like the audit log.
CREATE TABLE pos_stock_move (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    product_id  UUID NOT NULL REFERENCES pos_product (id),
    stock_key   VARCHAR(200) NOT NULL DEFAULT '',
    batch_id    UUID REFERENCES pos_stock_batch (id),
    qty         INTEGER NOT NULL,              -- + in, - out, in stock units
    reason      VARCHAR(10) NOT NULL CHECK (reason IN ('RECEIVE', 'SALE', 'REFUND', 'COUNT', 'DAMAGE', 'EXPIRED')),
    line_id     UUID,                          -- the order line for SALE and REFUND
    cost        BIGINT,                        -- purchase cost per unit when receiving, in piastres
    note        VARCHAR(200),
    staff_id    UUID REFERENCES pos_staff (id),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX pos_stock_move_product_idx ON pos_stock_move (product_id, created_at DESC);
CREATE INDEX pos_stock_move_line_idx ON pos_stock_move (line_id) WHERE line_id IS NOT NULL;
CREATE TRIGGER pos_stock_move_append_only BEFORE UPDATE OR DELETE ON pos_stock_move
    FOR EACH ROW EXECUTE FUNCTION forbid_audit_change();

-- ---------------------------------------------------------------- store credit (retail exchanges)
-- A refund to store credit issues a code; the customer spends it on the next sale.
CREATE TABLE pos_credit (
    id          UUID PRIMARY KEY,
    merchant_id UUID NOT NULL REFERENCES merchant (id),
    code        VARCHAR(16) NOT NULL UNIQUE,
    amount      BIGINT NOT NULL CHECK (amount > 0),
    balance     BIGINT NOT NULL CHECK (balance >= 0),
    order_id    UUID REFERENCES pos_order (id),   -- the order it was refunded from
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (balance <= amount)
);
ALTER TABLE pos_payment DROP CONSTRAINT pos_payment_method_check;
ALTER TABLE pos_payment ADD CONSTRAINT pos_payment_method_check CHECK (method IN ('CASH', 'SWNTQ', 'CREDIT'));
ALTER TABLE pos_payment ADD COLUMN credit_id UUID REFERENCES pos_credit (id);
ALTER TABLE pos_refund DROP CONSTRAINT pos_refund_method_check;
ALTER TABLE pos_refund ADD CONSTRAINT pos_refund_method_check CHECK (method IN ('CASH', 'SWNTQ', 'CREDIT'));
ALTER TABLE pos_refund ADD COLUMN credit_id UUID REFERENCES pos_credit (id);

-- ---------------------------------------------------------------- appointments (services)
ALTER TABLE pos_staff ADD COLUMN bookable BOOLEAN NOT NULL DEFAULT FALSE;  -- shows in the calendar and takes bookings

CREATE TABLE pos_appointment (
    id              UUID PRIMARY KEY,
    merchant_id     UUID NOT NULL REFERENCES merchant (id),
    staff_id        UUID NOT NULL REFERENCES pos_staff (id),
    product_id      UUID NOT NULL REFERENCES pos_product (id),
    customer_id     UUID REFERENCES app_user (id),
    customer_name   VARCHAR(120),
    customer_phone  VARCHAR(20),
    starts_at       TIMESTAMPTZ NOT NULL,
    ends_at         TIMESTAMPTZ NOT NULL,
    status          VARCHAR(10) NOT NULL CHECK (status IN ('BOOKED', 'ARRIVED', 'DONE', 'CANCELLED', 'NO_SHOW')),
    channel         VARCHAR(8) NOT NULL CHECK (channel IN ('POS', 'ONLINE')),
    note            VARCHAR(300),
    order_id        UUID REFERENCES pos_order (id),   -- the bill, made when the visit is checked out
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (ends_at > starts_at)
);
CREATE INDEX pos_appointment_day_idx ON pos_appointment (merchant_id, starts_at);
CREATE INDEX pos_appointment_staff_idx ON pos_appointment (staff_id, starts_at) WHERE status IN ('BOOKED', 'ARRIVED');
CREATE INDEX pos_appointment_customer_idx ON pos_appointment (customer_id, starts_at DESC);
