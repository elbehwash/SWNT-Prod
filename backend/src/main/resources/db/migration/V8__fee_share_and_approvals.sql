-- Fee changes need two people: a new price is proposed by one admin and takes effect only after a different
-- admin approves it. Rows already in the table were set by migrations and count as approved.
ALTER TABLE fee_rule
    ADD COLUMN status      VARCHAR(10) NOT NULL DEFAULT 'APPROVED' CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED')),
    ADD COLUMN proposed_by UUID,
    ADD COLUMN decided_by  UUID,
    ADD COLUMN decided_at  TIMESTAMPTZ,
    ADD CONSTRAINT fee_rule_four_eyes CHECK (decided_by IS NULL OR proposed_by IS NULL OR decided_by <> proposed_by);

CREATE INDEX fee_rule_in_force ON fee_rule (code, effective_from DESC) WHERE status = 'APPROVED';

-- Egypt Post's share of SWNTQ's merchant fee, as a rate of that fee (3000 = 30%). Agreed model: SWNTQ 70%, Egypt Post 30%.
INSERT INTO fee_rule (id, code, rate_bps, fixed_amount, min_amount, tax_bps, effective_from, note) VALUES
    (gen_random_uuid(), 'EGYPT_POST_FEE_SHARE', 3000, 0, NULL, 0, '2026-01-01 00:00+02',
     'Egypt Post share of the SWNTQ merchant fee: 30% (SWNTQ keeps 70%). Editable; proposal to Egypt Post'),
-- SWNTQ's merchant fee as agreed in the plan: 1% of the sale, paid by the merchant.
    (gen_random_uuid(), 'MERCHANT_FEE', 100, 0, NULL, 0, '2026-12-01 00:00+02',
     'SWNTQ merchant fee 1% (plan, Dec 2026). Editable');

ALTER TABLE payment ADD COLUMN ep_share BIGINT NOT NULL DEFAULT 0 CHECK (ep_share >= 0);
ALTER TABLE payment_refund ADD COLUMN ep_share_returned BIGINT NOT NULL DEFAULT 0 CHECK (ep_share_returned >= 0);
ALTER TABLE payment_refund ADD COLUMN ep_transfer_ref VARCHAR(80);
ALTER TABLE payment_refund ADD COLUMN refunded_to VARCHAR(20) NOT NULL DEFAULT 'WALLET' CHECK (refunded_to IN ('WALLET', 'EGYPT_POST_ACCOUNT'));
