-- Payments domain: merchants, customers and their linked Egypt Post accounts,
-- fee rules, payment intents and attempts, idempotency, outbox, payouts and
-- reconciliation. Sensitive values (national IDs, phone numbers, Post account
-- numbers, Post registration ids) are stored encrypted (*_enc) with a keyed
-- hash (*_hash) where a lookup is needed.

CREATE SCHEMA IF NOT EXISTS payments;

CREATE TABLE payments.merchants (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name                text NOT NULL,
  name_ar             text,
  category            text NOT NULL CHECK (category IN
                        ('restaurant', 'cafe', 'pharmacy', 'clothing', 'retail', 'other')),
  plan_id             text,
  status              text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended')),
  api_key_hash        text NOT NULL UNIQUE,
  api_key_prefix      text NOT NULL,
  payout_account_enc  text,
  payout_account_last4 text,
  created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE payments.customers (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  phone_hash         text NOT NULL UNIQUE,
  phone_enc          text NOT NULL,
  full_name          text,
  national_id_hash   text UNIQUE,
  national_id_enc    text,
  post_reg_id_enc    text,
  pin_hash           text,
  status             text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'blocked')),
  created_at         timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE payments.otp_challenges (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  phone_hash   text NOT NULL,
  code_hash    text NOT NULL,
  expires_at   timestamptz NOT NULL,
  attempts     int NOT NULL DEFAULT 0,
  consumed_at  timestamptz,
  created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX otp_phone_idx ON payments.otp_challenges (phone_hash, created_at DESC);

CREATE TABLE payments.linked_accounts (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),  -- the account token
  customer_id          uuid NOT NULL REFERENCES payments.customers (id),
  account_number_hash  text NOT NULL,
  account_number_enc   text NOT NULL,
  last4                text NOT NULL,
  account_type_raw     text NOT NULL,     -- Post's Arabic label
  kind                 text NOT NULL CHECK (kind IN ('current', 'savings', 'unknown')),
  post_status          text NOT NULL,
  eligible             boolean NOT NULL,
  is_default           boolean NOT NULL DEFAULT false,
  linked_at            timestamptz NOT NULL DEFAULT now(),
  removed_at           timestamptz,
  UNIQUE (customer_id, account_number_hash)
);
CREATE UNIQUE INDEX linked_accounts_one_default
  ON payments.linked_accounts (customer_id) WHERE is_default AND removed_at IS NULL;

-- Fee rules are dated and versioned; a change is a new version that a second
-- person approves. Payments store the (id, version) they used.
CREATE TABLE payments.fee_rules (
  id                 text NOT NULL,
  version            int NOT NULL CHECK (version > 0),
  name               text NOT NULL,
  merchant_id        uuid,
  plan_id            text,
  merchant_category  text,
  method             text,
  min_amount         bigint,
  max_amount         bigint,
  swntq_rate_bp      int NOT NULL,
  swntq_fixed        bigint NOT NULL DEFAULT 0,
  swntq_min          bigint,
  swntq_max          bigint,
  swntq_payer        text NOT NULL CHECK (swntq_payer IN ('merchant', 'customer', 'split')),
  customer_share_bp  int,
  post_model         text NOT NULL CHECK (post_model IN ('none', 'own_rate', 'share_of_swntq_fee')),
  post_rate_bp       int,
  post_min           bigint,
  post_max           bigint,
  post_tier_size     bigint,
  post_paid_by       text CHECK (post_paid_by IN ('customer', 'swntq')),
  post_share_bp      int,
  vat_rate_bp        int NOT NULL,
  valid_from         timestamptz NOT NULL,
  valid_to           timestamptz,
  status             text NOT NULL DEFAULT 'pending_approval'
                       CHECK (status IN ('pending_approval', 'approved', 'rejected')),
  created_by         text NOT NULL,
  approved_by        text,
  created_at         timestamptz NOT NULL DEFAULT now(),
  approved_at        timestamptz,
  PRIMARY KEY (id, version),
  CHECK (approved_by IS NULL OR approved_by <> created_by)
);

CREATE TABLE payments.payment_intents (
  id                       uuid PRIMARY KEY,           -- also Egypt Post TrxId
  merchant_id              uuid NOT NULL REFERENCES payments.merchants (id),
  method                   text NOT NULL CHECK (method IN ('qr', 'approval', 'link')),
  status                   text NOT NULL CHECK (status IN
                             ('awaiting_payer', 'processing', 'unknown', 'succeeded', 'failed',
                              'declined', 'expired', 'cancelled', 'refunded')),
  amount                   bigint NOT NULL CHECK (amount > 0),
  currency                 char(3) NOT NULL DEFAULT 'EGP',
  reference                text,
  description              text,
  approval_phone_hash      text,
  link_token               text UNIQUE,
  customer_id              uuid REFERENCES payments.customers (id),
  linked_account_id        uuid REFERENCES payments.linked_accounts (id),
  fee_rule_id              text NOT NULL,
  fee_rule_version         int NOT NULL,
  customer_pays            bigint NOT NULL,
  merchant_receives        bigint NOT NULL,
  swntq_fee_gross          bigint NOT NULL,
  swntq_fee_from_customer  bigint NOT NULL,
  vat                      bigint NOT NULL,
  vat_from_customer        bigint NOT NULL,
  post_fee                 bigint NOT NULL,
  post_fee_from_customer   bigint NOT NULL,
  swntq_net                bigint NOT NULL,
  expires_at               timestamptz NOT NULL,
  post_ref                 text,
  ledger_entry_id          uuid,
  payout_id                uuid,
  failure_code             text,
  failure_message          text,
  resolve_attempts         int NOT NULL DEFAULT 0,
  resolver_lease_until     timestamptz,
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now(),
  confirmed_at             timestamptz,
  completed_at             timestamptz,
  CHECK (customer_pays = merchant_receives + post_fee + swntq_net + vat)
);
CREATE INDEX intents_merchant_idx ON payments.payment_intents (merchant_id, created_at DESC, id DESC);
CREATE INDEX intents_status_idx ON payments.payment_intents (status, updated_at);
CREATE INDEX intents_approval_idx ON payments.payment_intents (approval_phone_hash)
  WHERE status = 'awaiting_payer';
CREATE INDEX intents_customer_idx ON payments.payment_intents (customer_id, created_at);

-- One row per call to Egypt Post (MsgId = id), for audit and reconciliation.
CREATE TABLE payments.payment_attempts (
  id           uuid PRIMARY KEY,
  payment_id   uuid NOT NULL,
  step         text NOT NULL CHECK (step IN ('execute', 'reverse', 'status', 'credit')),
  outcome      text NOT NULL DEFAULT 'pending' CHECK (outcome IN
                 ('pending', 'succeeded', 'rejected', 'unknown', 'unavailable', 'not_found', 'error')),
  post_status  int,
  post_ref     text,
  detail       text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  finished_at  timestamptz
);
CREATE INDEX attempts_payment_idx ON payments.payment_attempts (payment_id, created_at);

-- Idempotency-Key store: same key + same body returns the stored response for 7 days.
CREATE TABLE payments.idempotency_keys (
  scope         text NOT NULL,
  key           text NOT NULL,
  request_hash  text NOT NULL,
  status_code   int,                 -- NULL while the first request is still running
  response      jsonb,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (scope, key)
);
CREATE INDEX idempotency_created_idx ON payments.idempotency_keys (created_at);

-- Transactional outbox: written in the same transaction as the change it describes.
CREATE TABLE payments.outbox (
  id            bigserial PRIMARY KEY,
  topic         text NOT NULL,
  key           text NOT NULL,
  payload       jsonb NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  published_at  timestamptz
);
CREATE INDEX outbox_unpublished_idx ON payments.outbox (id) WHERE published_at IS NULL;

CREATE TABLE payments.payouts (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),   -- Egypt Post TrxId of the credit
  merchant_id      uuid NOT NULL REFERENCES payments.merchants (id),
  business_date    date NOT NULL,
  amount           bigint NOT NULL CHECK (amount > 0),
  payment_count    int NOT NULL,
  status           text NOT NULL CHECK (status IN ('pending', 'paid', 'failed', 'unknown')),
  post_ref         text,
  ledger_entry_id  uuid,
  failure_message  text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (merchant_id, business_date)
);

CREATE TABLE payments.recon_runs (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_date  date NOT NULL,
  status         text NOT NULL CHECK (status IN ('balanced', 'exceptions')),
  summary        jsonb NOT NULL,
  created_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX recon_runs_date_idx ON payments.recon_runs (business_date, created_at DESC);

CREATE TABLE payments.recon_items (
  id             bigserial PRIMARY KEY,
  run_id         uuid NOT NULL REFERENCES payments.recon_runs (id),
  result         text NOT NULL CHECK (result IN
                   ('matched', 'missing_at_post', 'missing_at_swntq', 'amount_mismatch')),
  trx_id         text,
  direction      text,
  swntq_amount   bigint,
  post_amount    bigint,
  post_ref       text,
  note           text
);

-- Suggested starting fee rule (editable in the admin API; a new version replaces it):
-- Swntq 1% paid by the merchant + 14% VAT; Egypt Post 0.7%, minimum EGP 6, tiered per
-- EGP 50,000, paid by the customer.
INSERT INTO payments.fee_rules
  (id, version, name, swntq_rate_bp, swntq_fixed, swntq_payer, post_model, post_rate_bp,
   post_min, post_tier_size, post_paid_by, vat_rate_bp, valid_from, status, created_by,
   approved_by, approved_at)
VALUES
  ('default', 1, 'Default: Swntq 1% (merchant) + Egypt Post 0.7% min EGP 6 (customer)',
   100, 0, 'merchant', 'own_rate', 70, 600, 5000000, 'customer', 1400,
   '2026-01-01T00:00:00Z', 'approved', 'seed', 'seed-review', now());
