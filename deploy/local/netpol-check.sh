#!/usr/bin/env bash
# Proves the zero-trust network rules: a pod outside the swntq namespace must NOT reach the database,
# the API pods, Valkey or Kafka directly (only the gateway may reach the API).
set -euo pipefail
kubectl delete pod np-probe -n default --ignore-not-found >/dev/null
kubectl run np-probe -n default --restart=Never --image=valkey/valkey:8.1 --command -- bash -c '
for t in swntq-pg-rw.swntq:5432 swntq-api.swntq:8080 swntq-valkey.swntq:6379 swntq-kafka.swntq:9092; do
  h=${t%:*}; p=${t#*:}
  if timeout 3 bash -c "</dev/tcp/$h.svc.cluster.local/$p" 2>/dev/null; then echo "FAIL  $t is reachable"; else echo "ok    $t blocked"; fi
done' >/dev/null
kubectl wait -n default --for=jsonpath='{.status.phase}'=Succeeded pod/np-probe --timeout=90s >/dev/null
out=$(kubectl logs -n default np-probe); kubectl delete pod np-probe -n default >/dev/null
echo "$out"; ! grep -q FAIL <<<"$out"
