# Egypt Post adapter

Swntq talks to Egypt Post (ENPO) through one interface, `EgyptPostGateway`
(`packages/egypt-post/src/types.ts`), and one service, `post-adapter`, which is
the only workload allowed a network route to Post.

```
payments --JSON--> post-adapter --XML over HTTPS (mTLS)--> Egypt Post App Connect
                                 \--(dev/test)---------> post-simulator
```

## Operations

| Operation        | Post today | Path                                   | Used for                                                                |
| ---------------- | ---------- | -------------------------------------- | ----------------------------------------------------------------------- |
| `register`       | Yes        | `/enpo/swntq/register`                 | Link a customer: returns `regID` and every account for the national ID  |
| `execute`        | Yes        | `/enpo/swntq/payment/execute`          | Debit the payer into Swntq's transit account                            |
| `reverse`        | Yes        | `/enpo/swntq/payment/reverse`          | Same-day full refund; resolving an unknown result (only if Post agrees) |
| `statusInquiry`  | **No**     | proposed `/enpo/swntq/payment/status`  | Resolve timeouts without a second debit                                 |
| `balanceInquiry` | **No**     | proposed `/enpo/swntq/account/balance` | Show balance in the app (Addendum 2, item 5)                            |
| `credit`         | **No**     | proposed `/enpo/swntq/payment/credit`  | Daily merchant payouts from the transit account                         |
| `statement`      | **No**     | proposed `/enpo/swntq/statement`       | Daily reconciliation (contract clause 3)                                |

The four missing operations are written into the interface so the payment core
is built against them now. The simulator implements them with XML that Swntq
proposes to Post. The real client refuses them (`PostOperationUnavailableError`)
unless `POST_EXTENSIONS_ENABLED=true`, which the adapter does not allow in
production. The API reports this cleanly: reconciliation and payouts return
`501 post_operation_unavailable`, balances show `not_offered_by_post`.

## Message fields (from Post's test collection)

- `RegisterReq`: `MsgId`, `IdentityNum`, `MobileNum`, `CustomerName`, `CustomerType` (`I`).
  `RegisterResp`: `MsgId`, `Status` (0 new, 2 already registered), `regID`,
  `Accounts/item[AccountNumber, AccountStatus, AccountType]`, `Cause`.
- `PaymentReq`: `MsgId`, `TrxId`, `RegID`, `AcctNum`, `TrnsCode` (`C`), `OperationCode` (`P`),
  `Amt`, `BenficaryFees` (Post's spelling), `CompanyFees`. `PaymentResp`: `MsgId`, `Status` (0 done), `RefNum`, `Cause`.
- `ReverseReq`: `MsgId`, `RegID`, `OrgTransID` (the original `TrxId`). `ReverseResp`: `Status` 0 done,
  11 registration not found, 15 reference not found.

`regID` and `RefNum` are longer than JavaScript's safe integers, so the parser
keeps every value as a string. Amounts are sent as decimals with two places.

## How Swntq fills the payment call

| Field                       | Value                                                    | Note                                                                |
| --------------------------- | -------------------------------------------------------- | ------------------------------------------------------------------- |
| `TrxId`                     | Swntq payment id (UUID)                                  | Stable across retries, so Post sees a retry as the same transaction |
| `MsgId`                     | New id per attempt                                       | Each attempt is a row in `payments.payment_attempts`                |
| `Amt`                       | What the customer pays (amount + any customer-paid fees) |                                                                     |
| `BenficaryFees`             | Egypt Post's fee                                         | **Assumption**: Post keeps it at source                             |
| `CompanyFees`               | Swntq's fee + VAT                                        | **Assumption**: informational                                       |
| `TrnsCode`, `OperationCode` | `C`, `P` (config)                                        | **Meaning to confirm with Post**                                    |

With `POST_FEE_DEDUCTED_AT_SOURCE=true` (default) the ledger books Post's fee as
settled inside the payment entry, so the transit account moves by
`Amt − BenficaryFees`, which is what the simulator's statement shows.

## Failure handling

| What happened                                 | Error class               | Payment becomes                                                                  |
| --------------------------------------------- | ------------------------- | -------------------------------------------------------------------------------- |
| Post answered with a non-zero status          | (result) `rejected`       | `failed`, with a reason (51 insufficient balance, 52 blocked; others to confirm) |
| Connection refused, DNS failure, circuit open | `PostUnavailableError`    | `failed` right away: nothing was sent                                            |
| Timeout, reset, HTTP 5xx, unreadable reply    | `PostOutcomeUnknownError` | `unknown`: never executed again                                                  |

Unknown payments are resolved by a background job after
`UNKNOWN_RESOLVE_AFTER_SECONDS` (longer than Post's own processing timeout):

1. `statusInquiry` when Post offers it: done → `succeeded` (ledger posted), not done → `failed`.
2. Otherwise, only with `UNKNOWN_REVERSE_FALLBACK=true` (needs Post's written agreement):
   `reverse` on the same `TrxId`. Status 15 means it never happened; status 0 means it
   happened and is now undone. Either way the payment is `failed` and the customer pays again.
3. Otherwise it stays `unknown` and operations are alerted after 5 attempts.

The circuit breaker opens when more than 20% of calls fail within a minute
(at least 10 calls) and fails fast for 30 seconds, then lets a few trial calls through.

## Simulator scenarios

Any 14-digit national ID registers and gets one current account (EGP 10,000) and
one savings account (not eligible). The piastres of `Amt` pick a scenario:

| Piastres | Behaviour                                                     |
| -------- | ------------------------------------------------------------- |
| `.51`    | rejected, insufficient balance (51)                           |
| `.52`    | rejected, account blocked (52)                                |
| `.13`    | Post debits, but the reply arrives after the client's timeout |
| `.14`    | no reply and nothing debited                                  |
| `.50`    | Post debits, then answers HTTP 500                            |

A repeated `TrxId` returns the original result and never debits twice.

## Questions still open with Egypt Post

From Phase 4: meaning of `TrnsCode`/`OperationCode`; which fee goes in which
field and whether the payer is debited `Amt` or `Amt` + fees; the full list of
`Status` and `AccountStatus` codes; whether savings accounts can be debited;
dates for status inquiry, balance inquiry, credit and statement; reversal time
limits and partial reversals; throughput limit and SLA; authentication (mTLS)
and the private link. The adapter keeps each of these in one place (config or
this package) so an answer is a small change.
