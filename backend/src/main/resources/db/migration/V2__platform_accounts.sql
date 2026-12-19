-- Platform-level ledger accounts with fixed ids.
INSERT INTO ledger_account (id, owner_type, owner_id, type, normal_side, lazy_balance) VALUES
    ('00000000-0000-0000-0000-00000000f001', 'PLATFORM', NULL, 'FUNDING_FLOAT',      'DEBIT', TRUE),   -- customer money held at Egypt Post
    ('00000000-0000-0000-0000-00000000f002', 'PLATFORM', NULL, 'FEE_REVENUE',        'CREDIT', TRUE),  -- fees collected, not yet split
    ('00000000-0000-0000-0000-00000000f003', 'PLATFORM', NULL, 'SWNTQ_REVENUE',      'CREDIT', TRUE),  -- SWNTQ share of fees
    ('00000000-0000-0000-0000-00000000f004', 'PLATFORM', NULL, 'EGYPT_POST_PAYABLE', 'CREDIT', TRUE);  -- Egypt Post share of fees
