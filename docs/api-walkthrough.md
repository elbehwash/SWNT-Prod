# API walkthrough

The full loop against the local stack (`docker compose up --build`). Everything
here is synthetic: the simulator invents Post accounts for any national ID.
Amounts are **piastres** (`50000` = EGP 500.00).

```bash
B=http://localhost:8080
J='content-type: application/json'
```

## 1. Back office creates a merchant

```bash
curl -s -XPOST $B/v1/admin/merchants -H 'authorization: Bearer dev-admin-alice' -H "$J" \
  -d '{"name":"Demo Cafe","name_ar":"كافيه تجريبي","category":"cafe","payout_account_number":"99990000001234"}'
# -> { "id": "...", "api_key": "sk_live_..." }   (shown once, stored only as a hash)
KEY=sk_live_...
```

## 2. Customer signs in, sets a PIN, links Egypt Post accounts

```bash
curl -s -XPOST $B/v1/customer/auth/otp -H "$J" -d '{"phone":"01012345678"}'
# -> { "expires_in": 180, "dev_code": "123456" }   (dev_code only with OTP_DEV_ECHO=true)
curl -s -XPOST $B/v1/customer/auth/verify -H "$J" -d '{"phone":"01012345678","code":"123456"}'
TOK=...   # the "token"
curl -s -XPOST $B/v1/customer/pin -H "authorization: Bearer $TOK" -H "$J" -d '{"pin":"482915"}'
curl -s -XPOST $B/v1/customer/linked-accounts/link -H "authorization: Bearer $TOK" -H "$J" \
  -d '{"national_id":"29001011234567","full_name":"Demo Customer"}'
# -> current account (eligible, default) and savings account (not eligible), last 4 digits only
```

## 3. Merchant takes a QR payment

```bash
curl -s "$B/v1/fees/quote?amount=500&method=qr" -H "authorization: Bearer $KEY"
# -> customer_pays 50600 (Post's EGP 6 minimum), merchant_receives 49430 (1% + 14% VAT)
curl -s -XPOST $B/v1/payments -H "authorization: Bearer $KEY" -H 'idempotency-key: sale-0001' -H "$J" \
  -d '{"amount":50000,"method":"qr","reference":"T12-0042"}'
# -> { "id": "...", "status": "awaiting_payer", "qr_payload": "SWNTQ1:..." }
```

`method` can also be `approval` (add `"customer_phone"`; the request appears in
the customer's `GET /v1/customer/approvals`) or `link` (returns `payment_url`).

## 4. Customer scans and pays

```bash
curl -s -XPOST $B/v1/customer/payments/lookup -H "authorization: Bearer $TOK" -H "$J" -d '{"qr":"SWNTQ1:..."}'
curl -s -XPOST $B/v1/customer/payments/<id>/confirm -H "authorization: Bearer $TOK" \
  -H 'idempotency-key: pay-0001' -H "$J" -d '{"pin":"482915"}'
# -> 200 { "status": "succeeded", "post_ref": "..." }   or 202 { "status": "unknown" } on a Post timeout
```

## 5. Refund, payouts, reconciliation, ledger

```bash
curl -s -XPOST $B/v1/payments/<id>/refund -H "authorization: Bearer $KEY" -H 'idempotency-key: refund-0001' -H "$J" -d '{}'
curl -s -XPOST $B/v1/admin/payouts/run -H 'authorization: Bearer dev-admin-alice' -H "$J" -d '{"business_date":"2027-01-15"}'
curl -s -XPOST $B/v1/admin/reconciliation/run -H 'authorization: Bearer dev-admin-bob' -H "$J" -d '{"business_date":"2027-01-15"}'
curl -s $B/v1/admin/ledger/trial-balance -H 'authorization: Bearer dev-admin-bob'
```

## 6. Change a fee (two people)

```bash
curl -s -XPOST $B/v1/admin/fee-rules/restaurants/versions -H 'authorization: Bearer dev-admin-alice' -H "$J" -d '{
  "name": "Restaurants: 1%, Post takes 30% of it",
  "scope": {"merchant_category": "restaurant"},
  "swntq_fee": {"rate_bp": 100, "fixed": 0},
  "swntq_fee_payer": "merchant",
  "post_fee": {"model": "share_of_swntq_fee", "share_bp": 3000},
  "vat_rate_bp": 1400,
  "valid_from": "2027-02-01T00:00:00+02:00"
}'
curl -s -XPOST $B/v1/admin/fee-rules/restaurants/versions/1/approve -H 'authorization: Bearer dev-admin-bob'
```

Rates are basis points (`100` = 1%). The proposer cannot approve their own change.

## Endpoints

| Who                     | Method and path                                                                                                                | Notes                                                   |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------- |
| Merchant (API key)      | `GET /v1/fees/quote?amount=500.00&method=qr`                                                                                   |                                                         |
|                         | `POST /v1/payments`                                                                                                            | Idempotency-Key required                                |
|                         | `GET /v1/payments`, `GET /v1/payments/{id}`                                                                                    | cursor pagination, `?status=`                           |
|                         | `POST /v1/payments/{id}/cancel`                                                                                                | while awaiting the payer                                |
|                         | `POST /v1/payments/{id}/refund`                                                                                                | full, same day, before payout; Idempotency-Key required |
| Customer (session)      | `POST /v1/customer/auth/otp`, `POST /v1/customer/auth/verify`                                                                  |                                                         |
|                         | `POST /v1/customer/pin`                                                                                                        | 6 digits                                                |
|                         | `POST /v1/customer/linked-accounts/link`, `GET /v1/customer/linked-accounts`, `POST /v1/customer/linked-accounts/{id}/default` |                                                         |
|                         | `GET /v1/customer/approvals`                                                                                                   | approval requests for this phone                        |
|                         | `POST /v1/customer/payments/lookup`                                                                                            | one of `qr`, `link_token`, `id`                         |
|                         | `POST /v1/customer/payments/{id}/confirm`                                                                                      | PIN; Idempotency-Key required                           |
| Back office (admin key) | `POST /v1/admin/merchants`                                                                                                     |                                                         |
|                         | `GET /v1/admin/fee-rules`, `POST /v1/admin/fee-rules/{id}/versions`, `.../{version}/approve`, `.../{version}/reject`           |                                                         |
|                         | `POST /v1/admin/payouts/run`, `POST /v1/admin/reconciliation/run`                                                              | need Post's credit and statement                        |
|                         | `POST /v1/admin/payments/resolve-unknown`, `GET /v1/admin/ledger/trial-balance`                                                |                                                         |
| Probes                  | `GET /healthz`, `GET /readyz`                                                                                                  | readyz lists which Post operations are available        |

Errors are RFC 9457 problem details with a stable `code`, `title`, `title_ar` and `request_id`.
