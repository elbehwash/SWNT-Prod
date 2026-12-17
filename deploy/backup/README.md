# Database backups and restore

## What is backed up
- **Base backups**: full copy of the database, daily at 01:00 in prod (`postgres.backup.schedule`), taken from a standby.
- **WAL archive**: every change, shipped continuously; a segment is closed at least every 60 s (`archiveTimeout`), so
  if every database server is lost at once, at most about a minute of data is missing from the backups.
- **Retention**: 35 days in prod, 14 in staging, 7 in dev. Older backups and WAL are removed by the plugin.

## Where it goes
An S3-compatible bucket (`postgres.backup.destinationPath`). On premises: Ceph RGW (or MinIO) on storage hosts, on a
separate network (only the database pods may reach it, by NetworkPolicy). In prod the store must:
- run on different physical hosts from the database VMs;
- encrypt at rest (`encryption: AES256`, or disk encryption on the storage hosts);
- have object lock / versioning on, so a stolen key cannot delete history;
- be copied off site every night (see the plan's DR section; this is the cheapest DR cover).

## Installing the plugin
- Production: install cert-manager, then the plugin's release manifest
  `https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.16.0/manifest.yaml`. Mirror both images
  (`plugin-barman-cloud` and `plugin-barman-cloud-sidecar`) into `registry.swntq.internal` first.
- Credentials: Secret `swntq-backup-s3` (keys `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY`), from Vault.
- Laptop: `deploy/local/backup-store.sh` installs the plugin (with self-made TLS instead of cert-manager) and a
  SeaweedFS S3 store, then enable `postgres.backup.enabled=true`.

## Restore drill (do it every quarter, keep the output)
`deploy/backup/restore-test.sh [--time "YYYY-MM-DD HH:MM:SS+03"]` builds a one-server copy beside production, checks
that every journal entry balances, prints how long it took, and deletes the copy. Production is untouched.

## Real restore (database lost or data damaged)
1. Stop writes: scale `swntq-api` and `swntq-worker` to 0.
2. Pick the moment: just before the damage (`targetTime`) or latest.
3. Install the release with a new cluster name for its own backups:
   `--set postgres.recovery.enabled=true --set postgres.backup.serverName=swntq-pg-r1 --set postgres.recovery.targetTime="..."`
   (the chart refuses to restore over the history it reads from).
4. When the cluster is ready, run the reconciliation report against Egypt Post for the gap, then scale the app up.
