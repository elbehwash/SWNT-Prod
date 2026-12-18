# SWNTQ

Payments platform for Egypt: a customer wallet app, a merchant POS app, and a backend that moves money through Egypt Post.

Technical design: https://claude.ai/artifact/JkfDaBRotSEK9b6jK49M6B

## What is in this repository

| Folder | What it is |
| --- | --- |
| `backend/` | Kotlin + Spring Boot 4 API on PostgreSQL: ledger, sign-in, wallet, QR payments, settlement, Egypt Post adapter, point of sale (`pos/`: menu, tables, staff PINs, cashier sessions, orders, kitchen, refunds, app ordering, audit log) |
| `apps/customer/` | Flutter app (Android + iOS): sign up, top up, scan and pay, history, order food from shops or a table QR. Arabic and English |
| `apps/merchant/` | Flutter point of sale (Android, iOS tablets and web): floor plan and register, cash and SWNTQ QR payments, split bills, kitchen screen, cash drawer sessions, app orders, refunds, works offline. `lib/pos/backoffice/` is the back office (menu, tables, staff, settings, sales, audit) and is also the merchant website (`flutter build web`, open with `?view=office`) |
| `apps/admin-console/` | Back-office web console for SWNTQ staff (React + TypeScript): Egypt Post and every later integration (on/off, sandbox/live, settings, encrypted keys, connection test, call log), fees, settlement, prefunding, two-admin approvals, audit log, staff. See `docs/admin-console.md` |
| `packages/swntq_core/` | Shared Flutter code: API client, device signing key, sign-in and PIN screens, strings, theme, POS models and pricing (same rules as the server), offline queue, bundled Arabic font |
| `infra/` | Docker Compose for local development |
| `.github/workflows/` | CI: backend tests on PostgreSQL, Flutter analyze and tests |
| `docs/egypt-post-api.md` | The interface specification Egypt Post builds to |
| `docs/admin-console.md` | How the back-office console works: roles, approvals, keys, audit, adding an integration |
| `swntq test cases.docx` | Test-case matrix (48 cases in 7 areas) |

## Run it locally

**Quickest: everything on one machine with Docker** (backend, database, console, both apps as web apps, and an Egypt Post simulator): `cd deploy/compose && ./start.sh` (Windows: `.\start.ps1`). See [deploy/compose/README.md](deploy/compose/README.md) for hardware minimums and a two-minute payment walkthrough.

Backend (needs Java 21 and PostgreSQL 16, or Docker):

```bash
cd infra && docker compose up -d postgres          # or use your own PostgreSQL with a database named swntq
cd ../backend && SPRING_PROFILES_ACTIVE=dev DB_PASSWORD=postgres ./gradlew bootRun
curl localhost:8080/actuator/health                 # {"status":"UP"}
```

The `dev` profile uses the mock Egypt Post and shows the SMS code in the app, so no SMS provider is needed.

Back-office console: start the backend with `SWNTQ_CONSOLE_BOOTSTRAP_EMAIL=you@example.com SWNTQ_CONSOLE_BOOTSTRAP_PASSWORD=<12+ characters>`, then `cd apps/admin-console && npm ci && npm run dev` and open http://localhost:5173. The first sign-in sets a new password and an authenticator app.

Apps (needs Flutter 3.50+ and an Android emulator or a phone):

```bash
cd apps/customer && flutter run      # the emulator reaches your computer at 10.0.2.2:8080
cd apps/merchant && flutter run
# a real phone or a server: flutter run --dart-define=API_BASE_URL=https://your-server
```

Try the full loop: sign up in the merchant app, register a business, type an amount and press Charge. Sign up in the customer app, tap Top up and use the test button to simulate cash at a post office, tap Scan & pay and scan the QR (on an emulator, use the keyboard icon to paste the code). The merchant screen turns green when the payment lands.


## Try it in a browser (demo)

`infra/demo/build_demo.sh` builds both apps for the web with a built-in test backend
(`--dart-define=DEMO=true`, see `packages/swntq_core/lib/src/demo/`) and puts them side by side on one
page with a test script. No server or database is needed. Demo builds never talk to a real backend
and must not be shipped to users.

## Tests

```bash
cd backend && ./gradlew test                                  # needs a database named swntq_test
cd packages/swntq_core && flutter test
LIVE_API=http://localhost:8080 flutter test test/live_api_test.dart   # Dart client against a running backend
cd apps/customer && flutter test; cd ../merchant && flutter test
```

## Egypt Post

The integration follows the signed contract (11 Feb 2024) and Annex 2 (11 Feb 2026). The interface Egypt Post builds to is in [docs/egypt-post-api.md](docs/egypt-post-api.md).

- **Pay:** straight from the customer's Egypt Post current account under a signed debit mandate. The app shows the linked account; SWNTQ holds no customer balance.
- **Stored value (off by default):** the SWNTQ balance and cash top-up at a post office stay behind `swntq.features.stored-value` (`STORED_VALUE_ENABLED=false`) until SWNTQ holds the CBE licence for it. When off, wallet payments and cash top-ups are refused and refunds go back to the customer's Egypt Post account.
- **Fees and the Egypt Post share:** versioned tables with effective dates (`/v1/admin/fees`). SWNTQ's merchant fee is 1% and Egypt Post receives 30% of it (`EGYPT_POST_FEE_SHARE`, 3000 bps; SWNTQ keeps 70%). Both are editable: one admin proposes a new rule with a future start date and a different admin approves it. The share is booked to `EGYPT_POST_PAYABLE` on every payment, returned pro rata on refunds, and reported daily as `FEE_SHARE_TO_EGYPT_POST`.
- **Egypt Post's XML API:** `HttpEgyptPostGateway` calls Egypt Post's existing endpoints `register`, `payment/execute` and `payment/reverse` (path set in the console, default `/enpo/swntq`). If SWNTQ cannot record a payment after Egypt Post approved it, the debit is reversed. Mandate status, balance, transfers, the daily statement and the report do not exist on Egypt Post's side yet and return "unavailable".
- **Settlement:** business dates skip Friday, Saturday and holidays. Each working-day morning SWNTQ pays merchants to their Egypt Post accounts and sends Egypt Post the report for the previous business date. On the value date (one working day later) it reconciles Egypt Post's statement, books what reached the bank, and queues every difference with a 3-working-day due date (`/v1/admin/settlement/exceptions`).
- **Prefunding:** SWNTQ's Egypt Post account must hold one day of debits; a monitor raises alerts (`/v1/admin/treasury`).

All calls to Egypt Post go through `EgyptPostGateway` (`backend/src/main/kotlin/com/swntq/rails`). The mock runs by default (`EGYPT_POST_MODE=mock`); implement `LiveEgyptPostGateway` when Egypt Post's endpoint exists.

The mock has fixed test values:

| Value | Result |
| --- | --- |
| Account number ending 0000 | Debit mandate pending |
| Account number ending 1111 | Debit mandate rejected |
| Account number ending 9999 | Account holds only EGP 10 |
| Debit or transfer of EGP 13.13 | Declined |
| Debit or transfer of EGP 99.99 | Egypt Post does not answer (timeout) |

## Payment links

A merchant creates a link for an amount in the back office (Payment links), with an optional note, customer mobile and validity (1 hour to 30 days), and shares it by WhatsApp or SMS. The link (`https://pay.swntq.com/l/<code>`, base set by `PAYMENT_LINK_BASE_URL`) opens the customer app, which pays it from the customer's Egypt Post account like any other payment: same PIN, device signature, limits, fee and Egypt Post share. Each link is paid once. `GET /v1/links/{code}` is public and shows only the merchant name, amount, note and status.

## ETA e-receipts

Each merchant issues B2C e-receipts under its own tax registration: the owner enters the RIN, activity code, branch address and the POS registered on ETA's portal (serial, client ID, client secret, pre-shared key; secrets are encrypted) in the back office (E-receipts). Every paid POS order and every refund is then queued, chained (each receipt's UUID covers the previous one) and sent to ETA in the background by `EtaReceiptService`; the till never waits for ETA. The shared ETA addresses and the on/off switch are in the console (ETA e-receipts integration). The receipt shows ETA's UUID and QR code.

Built from ETA's receipt v1.2 documentation; to check in ETA's pre-production system before the pilot: the UUID hashing, the tax sub-type (V009), the return receipt format, products' own item codes (`pos_product.eta_item_code`, the merchant's default code otherwise), and polling ETA for the final validation result (a receipt is "Sent to ETA" once ETA accepts the submission).

## Placeholders to replace before the pilot

- Confirm with Egypt Post the 70/30 share and how `Amt`, `BenficaryFees` and `CompanyFees` are filled (see docs/egypt-post-api.md).
- SWNTQ's 1% merchant fee: a business decision, editable in the console.
- Wallet limits per KYC tier (`swntq.limits`): must match the CBE limits Egypt Post applies.
- Islamic holidays: add each year through `/v1/admin/calendar/holidays` when announced.
- SMS sender (`LoggingSmsSender`): connect an Egyptian SMS gateway.
- Device key: move key generation into the phone's secure hardware (StrongBox / Secure Enclave).
- Live merchant events are per server; add Redis pub/sub when running more than one backend node.
- Secrets (`JWT_SECRET`, `DATA_KEY`, `LOOKUP_PEPPER`, `EGYPT_POST_HMAC_SECRET`, database password) come from Vault in production, never from the repository.

## Security rules in the code

- Money is whole piastres in `BIGINT`, never floating point.
- Every money movement is one balanced, append-only ledger entry; the database refuses edits and deletes.
- Payments and top-ups carry an `Idempotency-Key` and are signed by a key held on the phone.
- PIN is hashed with Argon2 and locks for 30 minutes after 5 wrong tries.
- National ID numbers are stored only as a keyed hash (for branch lookup) and AES-GCM ciphertext.
- Egypt Post's calls are verified by HMAC signature and timestamp, plus mutual TLS at the gateway.
- Daily reconciliation matches every cash collection, in-app debit and merchant transfer against Egypt Post's statement.
