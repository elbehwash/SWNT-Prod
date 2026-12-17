# Swntq platform (SWNT-Prod)

Swntq lets small shops (restaurants, cafés, pharmacies, clothing stores) take
payments straight from their customers' **Egypt Post accounts**: by QR code, by
an approval request in the customer app, or by a payment link. Swntq holds no
customer money: every payment is an Egypt Post debit, and Swntq keeps a
double-entry ledger of every piastre so each day reconciles with Post.

This repository is the greenfield platform described in the Phase 3
architecture (TypeScript services on Kubernetes in Swntq's own data centre).
**Version 0.1** is the first runnable increment of the payment core.

## What is in 0.1

| Part              | Where                                                   | What it does                                                                                                                                 |
| ----------------- | ------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- |
| Money             | `packages/money`                                        | Whole-piastre amounts, exact half-up rounding, EGP parsing                                                                                   |
| Fee engine        | `packages/fees`                                         | Editable, dated, versioned fee rules: Swntq fee, Egypt Post fee (own tiered rate or share), VAT, who pays                                    |
| Ledger            | `packages/ledger`                                       | Double-entry, append-only journal in PostgreSQL; the database itself refuses unbalanced or edited entries                                    |
| Egypt Post client | `packages/egypt-post`                                   | One interface for Post; XML client for the three operations Post has today, the four it lacks modelled as pending; circuit breaker           |
| post-adapter      | `services/post-adapter`                                 | The only service with a route to Egypt Post (JSON inside, XML + mTLS outside, masked call log)                                               |
| Post simulator    | `services/post-simulator`                               | Speaks Post's XML; also simulates the pending operations and failure cases (rejects, timeouts, late replies)                                 |
| Payments API      | `services/payments`                                     | Merchants, customers, linked Post accounts, payments (QR, approval, link), refunds, idempotency, payouts, reconciliation, fee administration |
| Deployment        | `deploy/helm/swntq`, `Dockerfile`, `docker-compose.yml` | Helm chart (HPA, PDB, network policies, migration job, optional CloudNativePG), one image per service                                        |
| CI                | `.github/workflows/ci.yml`                              | Build, type-check, format, unit + database tests, Helm lint + schema validation, image builds                                                |

Not in 0.1 (next increments): the Flutter customer and POS apps, the Next.js
merchant and admin portals, ETA e-receipts (payment events are already in the
outbox for it), KYC (ID scan and liveness), Keycloak and the APISIX gateway,
Kafka/Temporal (the outbox and an in-process scheduler stand in), branches and
staff, row-level security per merchant. See [docs/roadmap.md](docs/roadmap.md).

## The MVP loop

```mermaid
sequenceDiagram
    participant POS as Merchant (POS / API)
    participant API as payments
    participant C as Customer app
    participant AD as post-adapter
    participant P as Egypt Post
    POS->>API: POST /v1/payments (amount, qr) + Idempotency-Key
    API-->>POS: payment + QR payload, fees quoted
    C->>API: lookup QR, confirm with PIN
    API->>AD: execute (TrxId = payment id)
    AD->>P: PaymentReq (XML)
    P-->>AD: Status 0 + RefNum
    AD-->>API: succeeded
    API->>API: one transaction: status, ledger entry, outbox event
    API-->>C: paid
    Note over API,P: Daily: payouts (one credit per merchant) and reconciliation against Post's statement
```

## Run it locally

Needs Node 22, pnpm 10 and PostgreSQL 16 (or Docker).

```bash
pnpm install
pnpm build
# tests: unit tests need nothing; database tests need a PostgreSQL superuser URL
pnpm test:unit
TEST_DATABASE_URL=postgres://user:pass@localhost:5432/postgres pnpm test:db
```

The whole stack with Docker: `docker compose up --build`, then follow
[docs/api-walkthrough.md](docs/api-walkthrough.md) to create a merchant, sign a
customer in, link their (simulated) Post accounts and pay.

## Rules the code enforces

- Amounts are integers in piastres. No floating point touches money.
- Every money-moving `POST` needs an `Idempotency-Key`; a replay returns the first answer.
- A payment whose Egypt Post result is unknown (timeout) is **never executed again**.
  It is resolved by status inquiry, or, only if Egypt Post agrees, by reversing the same transaction id.
- The ledger is append-only and every entry balances; corrections are reversing entries.
- Fee changes are new dated versions, approved by a second person; payments keep the version they used.
- National IDs, phone numbers, Post account numbers and registration ids are encrypted (AES-256-GCM);
  lookups use keyed hashes. Full account numbers never leave the service except to Egypt Post.
- No credentials, addresses or real customer data from Egypt Post's test environment are in this repository.
  The simulator generates synthetic data.

## Documents

- [docs/egypt-post-adapter.md](docs/egypt-post-adapter.md): the Post API contract, what is real and what is pending, assumptions to confirm
- [docs/api-walkthrough.md](docs/api-walkthrough.md): the API end to end with curl
- [docs/roadmap.md](docs/roadmap.md): what comes next and in what order
- Design: Phase 1 discovery, Phase 2 MVP scope, Phase 3 architecture and Phase 4 payment method (Claude Docs in the project)

## Clickable demo

`demo/` holds a single-page, browser-only demo of the MVP loop (shop terminal, customer phone, back office).
It runs the real fee and ledger code from `packages/` bundled into `demo/engine.js`; Egypt Post is simulated in the page.
Rebuild the bundle after changing fees or ledger code:

```sh
npx -y esbuild@0.25.10 demo/src/engine.ts --bundle --format=iife --global-name=Swntq --target=es2020 \
  --alias:@swntq/money=./packages/money/src/index.ts --outfile=demo/engine.js
```
