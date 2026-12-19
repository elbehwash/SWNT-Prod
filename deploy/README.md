# Running SWNTQ on Kubernetes

Everything needed to run SWNTQ on Kubernetes: on a laptop, in staging, and in production on SWNTQ's own servers.
The plan behind it (hosting, sizing, security, disaster recovery, costs) is the
[production plan](https://claude.ai/artifact/LJSXZfUp1nPg8ynjf4XZsr).

```
deploy/
  helm/swntq/                 one chart for every environment
    values.yaml               production-shaped defaults
    values-dev.yaml           local cluster: mock Egypt Post, throwaway secrets, small sizes
    values-staging.yaml       production shape at a smaller size
    values-prod.yaml          own servers, images by digest, external Valkey and Kafka
    values-poc.yaml           one machine (deploy/poc): everything once, mock Egypt Post, plain HTTP
  images/backoffice-web/      Dockerfile + nginx config for the merchant website / web POS
  platform/                   own data center: registry mirror, HAProxy, storage classes, MetalLB, gateways, Kafka
  compose/                    one-machine proof of concept with Docker Compose (no Kubernetes): start.sh / start.ps1
  poc/                        one-machine proof of concept on k3s: install.sh
  backup/                     restore drill and runbook
apps/admin-console/Dockerfile staff console image (internal network only)
  local/                      local cluster scripts (kind, or k3s where kind cannot run)
backend/Dockerfile            backend image (distroless, non-root, read-only)
```

## What runs

| Piece | Kubernetes object | Notes |
| --- | --- | --- |
| API | Deployment `swntq-api` + HPA + PDB | Stateless, scales 3 to 40 pods on CPU; spread over racks; no scheduled jobs |
| Worker | Deployment `swntq-worker`, 1 replica, Recreate | Runs settlement and treasury jobs (`JOBS_ENABLED=true`), never two at once |
| Merchant website / web POS | Deployment `swntq-web` (nginx, unprivileged) | Same origin as its API calls (`/v1` routed to the API), strict CSP |
| Staff console | Deployment `swntq-console` + its own Gateway `swntq-internal` | Internal address only (GatewayClass `envoy-internal`), staff CIDR allow-list; forwards only `/v1/admin/` and `/v1/console-auth/` |
| Postgres | CloudNativePG `Cluster` `swntq-pg`, 3 instances | Synchronous replica (`dataDurability: required`): no committed payment is lost on failover. PgBouncer `Pooler` in staging/prod |
| Valkey (Redis) | StatefulSet in dev/staging; external HA in prod | Idempotency keys, rate limits, sessions (wired in step 2) |
| Kafka | KRaft StatefulSet in dev/staging; Strimzi in prod | Events via the outbox (wired in step 2) |
| Entry | Gateway API `Gateway` + `HTTPRoute` on Envoy Gateway | Only `/v1/...` is routable, except the console API (`/v1/admin/`, `/v1/console-auth/`: fixed 404); actuator is not. Egypt Post's partner API (`/partner/egypt-post/`) only from `gateway.partner.allowedCIDRs`. Per-IP rate limit, no retries on payments, TLS 1.3 only |

Security defaults in every environment: namespace enforces Pod Security `restricted`; every pod runs as non-root with
a read-only root filesystem, no capabilities, seccomp on, no service-account token; default-deny network policies
with one rule per allowed flow; health and metrics on a separate port (8081) that the gateway never routes to.

## Run it locally

```bash
deploy/local/up.sh                    # builds images, creates a kind cluster, installs Envoy Gateway + CloudNativePG, deploys SWNTQ
deploy/local/smoke.sh                 # sign-in through the gateway, plus checks that internal endpoints are closed
deploy/local/netpol-check.sh          # proves other namespaces cannot reach the database, API, Valkey or Kafka
deploy/local/down.sh
```

Where Docker-in-Docker is not allowed (some VMs and sandboxes), use k3s: see [local/k3s.md](local/k3s.md).

### Verified on 13 Dec 2026 (k3s v1.34.3, single node)

- All pods running: API x2, worker, website x2, Postgres x3 (healthy, synchronous replication), Kafka, Valkey.
- `smoke.sh`: 9 of 9 checks passed (OTP and sign-in through the gateway, 401 without a token, actuator 404,
  partner API 404, unknown host 404, website 200, website-origin API call reaches the API).
- Network policy check: from another namespace, Postgres, API, Valkey and Kafka were all blocked; the Kubernetes API
  (control) was reachable.
- Backend test suite: 14 of 14 passed after the Kubernetes changes.

## Environments

```bash
helm upgrade --install swntq deploy/helm/swntq -n swntq -f deploy/helm/swntq/values-staging.yaml
helm upgrade --install swntq deploy/helm/swntq -n swntq -f deploy/helm/swntq/values-prod.yaml \
  --set image.digest=sha256:... --set web.image.digest=sha256:...
```

Secrets are never in the chart outside dev: staging and prod read the `swntq-backend` Secret, which External Secrets
writes from Vault (step 4). The chart refuses `createDevSecret` when `global.environment=prod`.

## Backend changes for many pods (step 2)

| Change | Where | Why |
| --- | --- | --- |
| Transactional outbox relay to Kafka | `platform/Outbox.kt` | A payment and its event commit together; the worker ships events to `swntq.payment.completed` (12 partitions, keyed by merchant), at least once |
| Merchant live screens across pods | `MerchantEventsFromKafka`, `MerchantEventHub.deliver` | Every API pod reads the topic in its own group and pushes to the devices connected to it; duplicates dropped by payment id |
| Rate limits shared through Valkey | `platform/RateLimits.kt`, `AuthController` | Per IP when signed out, per user when signed in, tighter on paying; OTP codes per phone (3 per 10 min, 10 a day) and per address (30 an hour) against SMS pumping. Falls back to per-pod counting if Valkey is down |
| Read replicas | `platform/ReadReplica.kt`, `LedgerService.statement` | Statement/history reads go to `-ro` (or the read pooler); balances and limits always read the primary |
| Scheduler locks | `platform/Locks.kt`, `V6__platform_locks.sql` | Settlement and treasury jobs can never run twice at once, even if two workers overlap |
| Egypt Post bulkhead | `RailClient` | At most 200 Egypt Post calls in flight (on top of the timeout and circuit breaker) |

Idempotency stays in Postgres (unique key on the journal entry, inside the payment transaction): it is the only place
that can guarantee "charged once" together with the ledger. Valkey only carries counters.

POS notices (new online orders, kitchen tickets, table changes) reach every API pod through `swntq.pos.notice`
(`KafkaPosNotices`), so a shop's kitchen screen and till can be connected to different pods.

### Load test (k6, `deploy/loadtest`)

`payments.js` signs in merchants and customers, links each customer's (simulated) Egypt Post account, then runs a
constant rate of device-signed QR payments paid from that account (80%) and history reads (20%). This is the only
payment path while stored value is off; `-e WALLET=true` runs the older wallet flow instead. `run-in-cluster.sh RATE DURATION` runs it as a Job inside the
cluster. Deploy with `-f deploy/loadtest/values-loadtest.yaml` on top of the dev values (lifts per-address limits).

Result on the 4-vCPU sandbox (single k3s node also running 3 Postgres instances, Kafka, Valkey and k6 itself), 13 Dec 2026:
asked for 100 iterations/s for 60 s; it sustained about 25 payments/s plus reads, **0 errors in 4,007 requests**,
payment p99 3.85 s. The machine was CPU-bound, so this proves correctness under concurrency (every payment
committed once, all 2,348 outbox events relayed to Kafka), not capacity. The capacity numbers in the plan
(200 / 1,000 / 2,000 payments/s) are to be measured on the staging servers in step 6.

Egypt Post account payments, backend jar against local Postgres with the built-in Egypt Post mock (50 ms per call),
same 4-vCPU box also running k6, 19 Dec 2026:

| Asked for | Payments done | Errors | Payment p50 / p99 |
|---|---|---|---|
| 40/s, 60 s | 1,925 | 0 | 92 ms (p99) |
| 100/s, 60 s | 4,809 (61/s) | 0 of 7,061 requests | 83 ms / 956 ms |
| 200/s, 60 s | 8,062 (101/s) | 3 of 11,153 | 3.1 s / 17 s (CPU saturated: queueing, no collapse) |

The first runs at 100/s collapsed, which found two faults, both fixed: (1) a payment held its database connection while
waiting for Egypt Post, and the mock needed a second connection on the gateway thread, so the pool deadlocked; the
fee is now read on the request thread. (2) Database errors inside an Egypt Post call counted as Egypt Post failures
and opened the circuit breaker, blocking every payment for 30 s; they no longer do. Size `backend.dbPoolSize`
(default 40) to at least the number of payments you expect in flight at once, because each one keeps its connection
for the length of the Egypt Post call.

## Database backups, restore and least privilege (step 3)

Backups use the CloudNativePG Barman Cloud plugin (v0.16.0): a base backup on a schedule (daily in prod, taken from a
standby) plus continuous WAL archiving, so the database can be rebuilt to any second inside the retention window
(35 days in prod). The store is S3-compatible: Ceph RGW or MinIO on storage hosts that are not the database hosts.
Details and the restore runbook: [backup/README.md](backup/README.md).

The API and worker no longer log in as the schema owner. They use `swntq_app` (created by the operator), which can
read and write rows but cannot create, alter or drop anything, cannot touch the migration history, and cannot
update or delete ledger entries (`journal_entry`, `posting`). Each release runs a `swntq-migrate-<revision>` Job as
the owner; API and worker pods wait for it in an init container (`await-migrations`).

### Verified on 13 Dec 2026 (k3s, local S3 = SeaweedFS)

| Check | Result |
|---|---|
| Base backup to S3 | completed, WAL archiving healthy |
| Point-in-time restore to 17:12:37 UTC, after 469 more payments were made | 2,656 payments, 2,899 entries: exactly the state at that second; ledger balanced |
| Restore of the latest state | 3,125 payments, 3,418 entries (all of them); ledger balanced; ready in 54 s |
| App logs in as `swntq_app` | 30 connections as `swntq_app`, none as owner; smoke test 9/9 |
| `swntq_app` tries UPDATE/DELETE on ledger, CREATE/ALTER | refused (backend test, 19/19 tests pass) |

## Production pieces (step 4 to 6)

| Piece | Where | On in prod |
|---|---|---|
| Secrets from Vault through External Secrets (backend keys, database role, backup store, first console admin) | `templates/externalsecrets.yaml`, [platform/vault.md](platform/vault.md) | yes |
| TLS certificates from cert-manager: Let's Encrypt for public names, SWNTQ's own CA for the console | `templates/certificates.yaml`, `platform/cert-manager.yaml` | yes |
| Only signed SWNTQ images may run (Kyverno, cosign key or keyless GitHub signatures) | `templates/imagepolicy.yaml`, `.github/workflows/images.yml` | yes |
| Monitoring: scraping, 20 alert rules with runbooks, Grafana dashboard | `templates/monitoring.yaml`, [monitoring/README.md](monitoring/README.md) | yes |
| Gateway: sign-in limited to 20 a minute per address, security headers, encoded-slash rejection, HTTP to HTTPS | `templates/gateway.yaml` | yes |
| Egypt Post on its own hostname with mutual TLS | `gateway.partner.mtls` | when Egypt Post has a client certificate |
| Web application firewall (Coraza + OWASP Core Rule Set) | `gateway.waf` | start in DetectionOnly |
| Second site: database standby fed from the backup store, apps stopped until failover | `values-dr.yaml`, [dr/README.md](dr/README.md) | at the second site |
| Release images: build, vulnerability scan, SBOM, signature | `.github/workflows/images.yml` | on every `v*` tag |
| Argo CD project and applications (manual sync in prod) | [argocd/](argocd/) | |

Every environment renders and validates against the Kubernetes 1.34 and CRD schemas:

```bash
helm template t deploy/helm/swntq --kube-version 1.34.0 -f deploy/helm/swntq/values-prod.yaml \
  --set image.digest=sha256:... --set web.image.digest=sha256:... --set console.image.digest=sha256:... \
  --set 'gateway.partner.allowedCIDRs={198.51.100.0/28}' | kubeconform -strict -summary \
  -schema-location default -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
```

## Still to come

- Istio ambient (mTLS between pods); network policies already limit every flow.
- Loki and Tempo for logs and traces next to the metrics.
- Proxmox: Terraform and Ansible for the VMs, RKE2, storage and network (the install guide covers it by hand today).
