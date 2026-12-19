-- Business verification (KYB) for merchants, reviewed in the console. Until a business is approved it can take
-- payments only up to a monthly cap (swntq.kyc.unverified-monthly-cap).
CREATE TABLE merchant_verification (
    merchant_id            UUID PRIMARY KEY REFERENCES merchant (id),
    status                 VARCHAR(12) NOT NULL DEFAULT 'UNVERIFIED'
                           CHECK (status IN ('UNVERIFIED', 'SUBMITTED', 'APPROVED', 'REJECTED')),
    legal_name             VARCHAR(160),
    commercial_reg_no      VARCHAR(20),
    tax_reg_no             VARCHAR(9),
    owner_name             VARCHAR(120),
    owner_national_id_hash VARCHAR(64),     -- keyed HMAC, for duplicate checks without the ID in clear
    owner_national_id_enc  TEXT,            -- AES-GCM encrypted
    governorate            VARCHAR(40),
    address                VARCHAR(300),
    submitted_at           TIMESTAMPTZ,
    reviewed_by            UUID,
    reviewed_at            TIMESTAMPTZ,
    review_note            VARCHAR(300)
);
CREATE INDEX merchant_verification_status_idx ON merchant_verification (status, submitted_at);

-- When a device was last used to refresh its session, and why it was signed out.
ALTER TABLE device ADD COLUMN last_seen_at TIMESTAMPTZ;
ALTER TABLE device ADD COLUMN revoked_reason VARCHAR(40);

-- When a refresh token was used up, so that a second use well after rotation (a stolen copy) can be told apart from
-- two requests racing each other.
ALTER TABLE refresh_token ADD COLUMN revoked_at TIMESTAMPTZ;
