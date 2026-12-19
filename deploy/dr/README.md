# Second site: standby and failover

The second site runs the same Helm chart with `values-dr.yaml` on top of `values-prod.yaml` and the site values.

**While the primary site is healthy**
- The database is a CloudNativePG *replica cluster*: it replays the primary's WAL from the backup store, which the
  storage layer copies to the second site (Ceph RGW multisite or MinIO bucket replication). It is read-only.
- API and worker are installed with 0 pods: nothing here can take a payment, run settlement or send a report.
  This matters: two sites taking payments at once would split the ledger.
- Secrets come from the same Vault entries (replicated Vault or a performance standby), so encrypted data stays readable.

**What you can lose.** Payments committed in the last few seconds before the primary site died, if their WAL had
not reached the backup store yet (`archive_timeout` in the chart bounds this). Target: under 5 minutes of data
(RPO), back in service within 1 hour (RTO). Measure both in the twice-yearly drill below.

## Failover (the primary site is down and will not be back soon)

Decided by two people: the operations lead and a director. Then:

1. **Make sure the primary is really stopped** (power, or `kubectl scale --replicas=0` on its API and worker if
   reachable). Never promote while the primary could still take payments.
2. Promote the database at the second site:
   ```bash
   helm upgrade swntq deploy/helm/swntq -n swntq -f values-prod.yaml -f values-site.yaml -f values-dr.yaml \
     --set postgres.replica.enabled=false
   kubectl cnpg status swntq-pg -n swntq        # wait for "Primary instance" and the standby streaming
   ```
3. Start the apps (the same upgrade with the API and worker scaled up; migrations run first):
   ```bash
   helm upgrade swntq deploy/helm/swntq -n swntq -f values-prod.yaml -f values-site.yaml -f values-dr.yaml \
     --set postgres.replica.enabled=false --set api.replicas=3 --set api.autoscaling.enabled=true --set worker.replicas=1
   ```
4. Point the public names (api., office., partner.) at the second site's address (DNS with a short TTL, or move
   the address at the network edge). Tell Egypt Post's desk the partner endpoint moved if their side allowlists it.
5. In the console: check the Egypt Post connection test, the last settlement run and today's open differences.
   Run the reconciliation for the failover day as soon as Egypt Post's statement is available: it finds any
   payment Egypt Post debited that the lost seconds did not record, and the console's exception queue settles it.

## Back to the primary site

Rebuild the primary as a replica of the second site (`values-dr.yaml`-style values pointing the other way, with a
new `backup.serverName`), wait until it is in sync, then fail over again in a planned window.

## Drill (twice a year)

Restore the latest backup into a scratch namespace (deploy/backup/restore-test.sh), check the ledger balances and
the payment count against the primary, and time each step above. Write the measured RPO and RTO in this file.
