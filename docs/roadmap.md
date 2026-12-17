# Roadmap after 0.1

In the order the Phase 2 MVP needs them. Each is a reviewable pull request.

1. **Gateway and identity**: APISIX in front of `payments`, Keycloak for staff and
   merchants (roles, branches), replacing the 0.1 admin keys and merchant API keys
   for people (API keys stay for integrations).
2. **Merchant structure**: branches, staff, devices; per-merchant PostgreSQL
   row-level security and per-tenant data keys from the KMS/HSM.
3. **Customer app (Flutter)**: sign-in, Post account linking with ID scan and
   liveness, QR scan, approvals, receipts; device-bound PIN/biometric step-up.
4. **POS app (Flutter, Android POS)**: sales, QR display, approval requests, live
   payment status (Centrifugo), offline sales queue.
5. **Merchant and admin portals (Next.js)**: payments, payouts, fee rules with
   two-person approval, reconciliation exceptions. Brand: SWNTQ orange `#F47821`,
   black, brushed silver.
6. **ETA e-receipts**: a worker consuming `payment.succeeded` from the outbox.
7. **Events and workflows**: Kafka (Strimzi) with Debezium on the outbox; Temporal
   for unknown-payment resolution, payouts and reconciliation schedules.
8. **Egypt Post certification**: once Post ships status inquiry, balance, credit
   and statement, switch them on in the adapter and run Post's test script.
9. **Observability and DR**: OpenTelemetry traces, Prometheus metrics and alerts
   from Phase 4 (success rate, p95, unknown payments, transit balance), backups to
   the second site with restore drills.

Before real money: CBE/counsel confirmation of the transit-account model, Egypt
Post's written agreement on the open questions in `egypt-post-adapter.md`, a
penetration test, and rotation of every credential that was ever shared in files.
