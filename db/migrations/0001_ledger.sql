-- Ledger: double-entry, append-only journal. Amounts are whole piastres (bigint).
-- Nothing in ledger.entries or ledger.postings is ever updated or deleted:
-- a correction is a new entry that reverses the original.

CREATE SCHEMA IF NOT EXISTS ledger;

CREATE TABLE ledger.accounts (
  id           bigserial PRIMARY KEY,
  code         text NOT NULL UNIQUE,              -- e.g. transit, merchant_payable:<merchant id>
  name         text NOT NULL,
  type         text NOT NULL CHECK (type IN ('asset', 'liability', 'revenue', 'expense', 'equity')),
  merchant_id  uuid,
  currency     char(3) NOT NULL DEFAULT 'EGP' CHECK (currency = 'EGP'),
  created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ledger.entries (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key    text NOT NULL UNIQUE,
  request_hash       text NOT NULL,
  kind               text NOT NULL,                -- payment.captured, payment.reversed, payout, ...
  effective_date     date NOT NULL,                -- business day, Africa/Cairo
  payment_id         uuid,
  post_ref           text,                         -- Egypt Post RefNum: reconciliation joins on it
  reverses_entry_id  uuid UNIQUE REFERENCES ledger.entries (id),
  memo               text,
  metadata           jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX entries_payment_idx ON ledger.entries (payment_id);
CREATE INDEX entries_date_idx ON ledger.entries (effective_date);
CREATE INDEX entries_post_ref_idx ON ledger.entries (post_ref);

CREATE TABLE ledger.postings (
  id          bigserial PRIMARY KEY,
  entry_id    uuid NOT NULL REFERENCES ledger.entries (id),
  account_id  bigint NOT NULL REFERENCES ledger.accounts (id),
  direction   char(1) NOT NULL CHECK (direction IN ('D', 'C')),
  amount      bigint NOT NULL CHECK (amount > 0)
);
CREATE INDEX postings_entry_idx ON ledger.postings (entry_id);
CREATE INDEX postings_account_idx ON ledger.postings (account_id);

-- Running totals per account, updated in the same transaction as the postings.
-- Derived data: ledger.verify() recomputes them from the postings.
CREATE TABLE ledger.account_balances (
  account_id    bigint PRIMARY KEY REFERENCES ledger.accounts (id),
  debit_total   bigint NOT NULL DEFAULT 0 CHECK (debit_total >= 0),
  credit_total  bigint NOT NULL DEFAULT 0 CHECK (credit_total >= 0),
  updated_at    timestamptz NOT NULL DEFAULT now()
);

-- Append-only: refuse UPDATE, DELETE and TRUNCATE on the journal.
CREATE FUNCTION ledger.refuse_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'ledger is append-only: % on % is not allowed', TG_OP, TG_TABLE_NAME
    USING ERRCODE = 'restrict_violation';
END $$;

CREATE TRIGGER entries_append_only BEFORE UPDATE OR DELETE ON ledger.entries
  FOR EACH ROW EXECUTE FUNCTION ledger.refuse_change();
CREATE TRIGGER entries_no_truncate BEFORE TRUNCATE ON ledger.entries
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.refuse_change();
CREATE TRIGGER postings_append_only BEFORE UPDATE OR DELETE ON ledger.postings
  FOR EACH ROW EXECUTE FUNCTION ledger.refuse_change();
CREATE TRIGGER postings_no_truncate BEFORE TRUNCATE ON ledger.postings
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.refuse_change();

-- Balanced entries: checked at COMMIT, so all postings of an entry can be inserted first.
CREATE FUNCTION ledger.check_entry_balanced() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  d bigint;
  c bigint;
  n int;
BEGIN
  SELECT coalesce(sum(amount) FILTER (WHERE direction = 'D'), 0),
         coalesce(sum(amount) FILTER (WHERE direction = 'C'), 0),
         count(*)
    INTO d, c, n
    FROM ledger.postings WHERE entry_id = NEW.entry_id;
  IF n < 2 THEN
    RAISE EXCEPTION 'ledger entry % has % posting(s); at least 2 are required', NEW.entry_id, n
      USING ERRCODE = 'check_violation';
  END IF;
  IF d <> c THEN
    RAISE EXCEPTION 'ledger entry % is unbalanced: debits % <> credits %', NEW.entry_id, d, c
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER postings_balanced AFTER INSERT ON ledger.postings
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION ledger.check_entry_balanced();

-- Every entry must have postings: an entry row without any is caught at commit too.
CREATE FUNCTION ledger.check_entry_has_postings() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM ledger.postings WHERE entry_id = NEW.id) THEN
    RAISE EXCEPTION 'ledger entry % has no postings', NEW.id USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER entries_have_postings AFTER INSERT ON ledger.entries
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION ledger.check_entry_has_postings();

-- Integrity check: running totals equal the journal, and the journal is balanced overall.
CREATE FUNCTION ledger.verify() RETURNS TABLE (problem text) LANGUAGE sql STABLE AS $$
  SELECT format('account %s: stored totals D%s/C%s differ from journal D%s/C%s',
                a.code, b.debit_total, b.credit_total, coalesce(j.d, 0), coalesce(j.c, 0))
    FROM ledger.accounts a
    JOIN ledger.account_balances b ON b.account_id = a.id
    LEFT JOIN (
      SELECT account_id,
             sum(amount) FILTER (WHERE direction = 'D') AS d,
             sum(amount) FILTER (WHERE direction = 'C') AS c
        FROM ledger.postings GROUP BY account_id
    ) j ON j.account_id = a.id
   WHERE b.debit_total <> coalesce(j.d, 0) OR b.credit_total <> coalesce(j.c, 0)
  UNION ALL
  SELECT format('journal unbalanced: debits %s, credits %s', d, c)
    FROM (SELECT coalesce(sum(amount) FILTER (WHERE direction = 'D'), 0) AS d,
                 coalesce(sum(amount) FILTER (WHERE direction = 'C'), 0) AS c
            FROM ledger.postings) t
   WHERE d <> c
$$;
