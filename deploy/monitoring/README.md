# Monitoring, alerts and what to do when one fires

Install the monitoring stack once (`kube-prometheus-stack` with the values in `kube-prometheus-stack.yaml`), then
deploy SWNTQ with `monitoring.enabled=true` (on in `values-prod.yaml`). The chart adds:

- scraping of the API and worker (`/actuator/prometheus` on the management port, never public) and of Postgres;
- the alert rules below (`PrometheusRule <release>-alerts`);
- the **SWNTQ overview** Grafana dashboard: payments per second and their time, Egypt Post calls and their time,
  API errors, database replication, and tiles for every business check.

Severity: **critical** pages the on-call person at any hour; **warning** goes to the operations channel during
working hours; **info** is a daily digest. Routing is in `kube-prometheus-stack.yaml` (Alertmanager).

Business numbers come from the backend (`swntq_*` metrics): payments and Egypt Post calls by outcome with
latency histograms, the Egypt Post circuit breaker, and gauges the worker reads from the database every minute.

---

## api-down
No API pod answers: customers cannot sign in or pay. `kubectl -n swntq get pods -l app.kubernetes.io/name=swntq-api`
and `kubectl -n swntq describe pod <pod>`. Usual causes: the database is unreachable (see postgres-standby), a bad
release (roll back: `helm rollback swntq -n swntq`), or nodes down. The gateway keeps answering 503 meanwhile.

## worker-down
The single worker runs settlement (07:00), reconciliation (15:00), the daily report and e-receipts. Kubernetes
restarts it elsewhere; if it stays down, check its logs. Every job is idempotent: once it is back, run a missed
settlement from the console (Egypt Post > Settlement) for the business day it missed.

## api-errors
More than 2% of requests answer 5xx. Look at the dashboard's "API requests by status", then the API logs for the
stack trace. If it started with a release, roll back.

## payments-slow
1 payment in 100 takes more than 3 s. Compare with "Egypt Post debit time": if Egypt Post is slow, see
egypt-post-slow. Otherwise check database load (replication lag, CPU) and API pod CPU (the autoscaler should be
adding pods; check it reached its maximum).

## payments-failing
Payments fail for system reasons (not declines or limits). Usually Egypt Post is unreachable
(`partner_unavailable`). Check egypt-post-unavailable and the console's Egypt Post call log.

## egypt-post-circuit
After repeated failures the backend stops calling Egypt Post for 30 s at a time, so the app answers quickly instead
of hanging. Payments are refused meanwhile. Check the private link to Egypt Post (ping the endpoint from a worker
node, check the firewall), then call Egypt Post's operations desk. The circuit closes by itself once calls succeed.

## egypt-post-unavailable
More than 10% of calls to Egypt Post time out or fail. Same checks as egypt-post-circuit. A debit that timed out
is reversed automatically; the reconciliation report will show it as REVERSED_DEBIT.

## egypt-post-slow
Egypt Post takes more than 2 s for 1 debit in 20. Tell Egypt Post's desk with the time window from the dashboard.
If it reaches the 3 s timeout, debits start failing (see egypt-post-unavailable).

## daily-report
The contract requires the daily reconciliation report by the next working morning. Console: Egypt Post >
Settlement > Daily reports. While Egypt Post has no API to receive it, it shows **Ready**: download it, send it
the agreed way, then press **Mark as sent** and say how. If it shows **Failed**, press it again later or send by hand.

## reconciliation
A difference with Egypt Post is past the 3-working-day deadline (contract clause 6.3). Console: Settlement > Open
differences. Agree the figure with Egypt Post's settlement desk, then close it with what was agreed.

## prefund
SWNTQ's Egypt Post account may not cover a day of debits (Annex 2). Transfer from the bank to the Egypt Post
account, then record it in the console (Prefund). Debits start being declined when the balance runs out.

## settlement
A settlement run has payouts to merchants that failed. Console: Settlement. Usually a merchant's Egypt Post
account is closed or not linked: contact the merchant, then run that day's settlement again (it pays only what is left).

## e-receipts
The Tax Authority rejected e-receipts, or they wait more than an hour. The merchant website shows each receipt's
error (E-receipts page). Rejections are usually wrong item codes or tax registration details in the merchant's
ETA settings; a backlog usually means ETA's API is down (the worker retries with back-off).

## verification
Businesses wait for verification and are capped at EGP 20,000 a month until approved. Console: Businesses.

## postgres-standby
No synchronous standby: with zero-data-loss on, the primary stops accepting payments until one is back.
`kubectl -n swntq get cluster swntq-pg` and `kubectl cnpg status swntq-pg -n swntq`. If a standby's node is gone for
long, CloudNativePG recreates it elsewhere; to keep taking payments meanwhile (accepting a small loss window),
an admin can set `postgres.synchronous.enabled=false` temporarily, and must switch it back on after.

## postgres-lag
A replica is more than 30 s behind: history and reports read from replicas look stale. Check disk and network on
that replica's node.

## backups
No WAL archived for 15 minutes, or the newest base backup is older than 30 hours: point-in-time restore is at risk.
Check the S3 store (deploy/backup/README.md) and `kubectl cnpg status swntq-pg -n swntq` (Continuous Backup status).

## disk
A volume is more than 80% full. Grow the PVC (the storage class allows expansion) before it reaches 95%:
Postgres stops when its disk is full.
