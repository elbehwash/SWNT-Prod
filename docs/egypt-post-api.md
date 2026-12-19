# SWNTQ ↔ Egypt Post interface specification (draft v0.1)

Under the collection-services contract (11 Feb 2024) and Annex 2 (11 Feb 2026), Egypt Post adapts its software to an interface specification provided by SWNTQ. This document is that specification. It is a draft for review with Egypt Post's technical contact.

All amounts are integers in piastres (EGP × 100). All times are ISO 8601 with offset. Character set UTF-8, JSON bodies.

## Security (both directions)

- Mutual TLS 1.2+ with certificates exchanged out of band; IP allow-lists on both sides.
- Every request is also signed: `X-EP-Timestamp` (Unix seconds) and `X-EP-Signature` = base64(HMAC-SHA256(shared secret, `timestamp + "\n" + METHOD + "\n" + path + "\n" + body`)). Requests older than 5 minutes are rejected.
- Every money request carries a unique reference and is idempotent: repeating it returns the first result and never repeats the money movement.

## Part A. Egypt Post calls SWNTQ (cash top-up at a post office)

### A1. Customer lookup

`POST /partner/egypt-post/v1/customers/lookup`

```json
{ "nationalId": "29001011234567" }      // or { "phone": "01012345678" }
```

`200`: `{ "customerRef": "uuid", "maskedName": "M*** C****", "maxAmount": 2950000 }` (the most this customer can top up now). `404`: no SWNTQ customer.

### A2. Collection confirmation (after the customer pays cash)

`POST /partner/egypt-post/v1/collections/confirm`

```json
{ "collectionRef": "EP-unique-id", "customerRef": "uuid", "amount": 50000,
  "branchCode": "CAI-012", "collectedAt": "2026-12-13T10:15:00+02:00" }
```

`200`: `{ "status": "ACCEPTED", "receiptNumber": "uuid", "fee": 600, "businessDate": "2026-12-13" }`. The customer's SWNTQ balance is credited at once. Repeating the same `collectionRef` returns the same answer; reusing it with a different amount returns `409`.

## Part B. SWNTQ calls Egypt Post

| Call | Purpose | Request | Response |
| --- | --- | --- | --- |
| B1 Link account | Verify a customer's or merchant's current account and debit mandate | idempotencyKey, nationalId, phone, accountNumber | accountRef, masked number, mandateStatus (PENDING, ACTIVE, REJECTED, REVOKED), mandateRef |
| B2 Mandate status | Re-check a mandate | accountRef | mandateStatus |
| B3 Balance inquiry | Would a debit be approved now? | accountRef, amount | approved true/false |
| B4 Debit customer | In-app payment: debit the customer's account, credit SWNTQ's Egypt Post account | idempotencyKey, accountRef, amount, reference, businessDate | APPROVED with debitRef, or REJECTED with reason (insufficient_balance, no_mandate, …) |
| B5 Transfer to account | Pay a merchant from SWNTQ's Egypt Post account | idempotencyKey, toAccountRef, amount, reference, businessDate | transferRef, or REJECTED |
| B6 SWNTQ account balance | Prefund monitoring (must cover one day of debits) | none | balance |
| B7 Settlement report | SWNTQ's daily report, by the morning of the next working day | businessDate, CSV (below) | acknowledgement ref |
| B8 Statement | Egypt Post's record of a business date | businessDate | lines (ref, kind, amount), net transferred to SWNTQ's bank, SWNTQ account closing balance |

B4 must answer within 3 seconds. If SWNTQ gets no answer it retries with the same idempotencyKey; Egypt Post returns the original result and never debits twice.

## Business dates and settlement

- Working days are Sunday to Thursday, excluding official holidays. A transaction on a Friday, Saturday or holiday belongs to the next working day.
- Egypt Post transfers net cash collections (collections minus its fees) to SWNTQ's bank one working day after the business date.
- SWNTQ sends the settlement report (B7) by the morning of the next working day. If figures differ, Egypt Post pays the undisputed amount and the rest is settled within 3 working days.

### Settlement report CSV (B7)

```
record,reference,kind,amount_piastres,fee_piastres
D,EPC-0001,CASH_COLLECTION,50000,600
D,EPD-0042,IN_APP_DEBIT,20000,0
D,EPX-0007,MERCHANT_TRANSFER,29550,0
T,2026-12-13,CASH_TOTAL,50000,600
T,2026-12-13,IN_APP_DEBIT_TOTAL,20000,0
T,2026-12-14,EXPECTED_NET_TO_BANK,49400,0
```

## Egypt Post's existing XML API (what is wired today)

Egypt Post already exposes three XML endpoints. SWNTQ calls them through `HttpEgyptPostGateway`:

| SWNTQ call | Egypt Post endpoint | Fields sent | Read back |
| --- | --- | --- | --- |
| B1 Link account | `POST {path}/register` | MsgId, IdentityNum, MobileNum, CustomerName, CustomerType `I` | Status (0 ok, 2 already registered), regID, Accounts (number, status, type) |
| B4 Debit customer | `POST {path}/payment/execute` | MsgId, TrxId, RegID, AcctNum, TrnsCode `C`, OperationCode `P`, Amt, BenficaryFees, CompanyFees | Status 0 and RefNum |
| Reverse a debit | `POST {path}/payment/reverse` | MsgId, RegID, OrgTransID (the original TrxId) | Status (11 registration not found, 15 reference not found) |

TrxId is derived from the idempotency key, so a retry sends the same TrxId. Assumptions to confirm with Egypt Post:

- `Amt` is the amount the customer pays, in EGP with two decimals.
- `BenficaryFees` is 0 for an in-app purchase (the merchant pays the fee, not the customer).
- `CompanyFees` is SWNTQ's merchant fee for the payment; Egypt Post's 30% share of it is settled in the daily report (`FEE_SHARE_TO_EGYPT_POST`).
- B2, B3, B5, B6, B7 and B8 have no Egypt Post endpoint yet. Until they exist, merchant payouts, refunds and reconciliation cannot run against live Egypt Post.

## Open points to agree with Egypt Post

1. The fee for in-app debits (Annex 2 sets none) and the 70/30 split of SWNTQ's merchant fee.
2. Whether customers can open the current account and sign the debit mandate digitally.
3. Which flows count toward the prefund requirement ("one day of total debits").
4. Response-time and uptime commitments for B3 and B4, and an incident contact.
5. File or API delivery for B7 and B8, and the time each is available.
