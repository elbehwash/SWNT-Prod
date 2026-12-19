-- Daily reconciliation report for Egypt Post, version 2: refunds, reversals, SWNTQ fees and Egypt Post's share per line,
-- a fingerprint of the file, and a record of who sent it by hand while Egypt Post has no API to receive it.
ALTER TABLE settlement_report ADD COLUMN refund_count   INTEGER NOT NULL DEFAULT 0;
ALTER TABLE settlement_report ADD COLUMN refund_amount  BIGINT  NOT NULL DEFAULT 0;
ALTER TABLE settlement_report ADD COLUMN reversal_count INTEGER NOT NULL DEFAULT 0;
ALTER TABLE settlement_report ADD COLUMN swntq_fees     BIGINT  NOT NULL DEFAULT 0;
ALTER TABLE settlement_report ADD COLUMN fee_share      BIGINT  NOT NULL DEFAULT 0;
ALTER TABLE settlement_report ADD COLUMN sha256         VARCHAR(64);
ALTER TABLE settlement_report ADD COLUMN sent_by        UUID;
ALTER TABLE settlement_report ADD COLUMN sent_via       VARCHAR(40);
ALTER TABLE settlement_report ADD COLUMN sent_note      VARCHAR(200);
-- PENDING, SUBMITTED (by API), FAILED, READY (no API yet: download and send), SENT (sent by hand, recorded)
ALTER TABLE settlement_report ALTER COLUMN submit_status TYPE VARCHAR(16);
