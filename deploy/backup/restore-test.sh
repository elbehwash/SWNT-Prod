#!/usr/bin/env bash
# Restore drill: build a throwaway one-server copy of the payments database from the backups, to a chosen moment,
# check that the ledger is whole, report how long it took, then delete the copy. Production is not touched.
# Run it at least once a quarter (CBE EG-FinCSF asks for regular recovery tests) and keep the output as evidence.
#
#   deploy/backup/restore-test.sh                                  latest state in the backups
#   deploy/backup/restore-test.sh --time "2026-12-13 17:20:00+03"  point in time
#   deploy/backup/restore-test.sh --keep                           leave the copy running for inspection
#
# Needs kubectl access to the namespace, and psql on this machine.
set -euo pipefail
NS=${NS:-swntq}
SRC=${SRC:-swntq-pg}
NAME=${NAME:-swntq-pg-restore}
PORT=${PORT:-15432}
TARGET_TIME=""; KEEP=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --time) TARGET_TIME=$2; shift 2 ;;
    --keep) KEEP=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
k() { kubectl -n "$NS" "$@"; }
jp() { k get cluster "$SRC" -o jsonpath="$1"; }

STORE=$(jp '{.spec.plugins[?(@.name=="barman-cloud.cloudnative-pg.io")].parameters.barmanObjectName}')
[[ -n $STORE ]] || { echo "cluster $SRC has no backups configured" >&2; exit 1; }
SERVER=$(jp '{.spec.plugins[?(@.name=="barman-cloud.cloudnative-pg.io")].parameters.serverName}'); SERVER=${SERVER:-$SRC}
IMAGE=$(jp '{.spec.imageName}'); UID_=$(jp '{.spec.postgresUID}')
SIZE=$(jp '{.spec.storage.size}'); WALSIZE=$(jp '{.spec.walStorage.size}')
SC=$(jp '{.spec.storage.storageClass}')

cleanup() {
  [[ -n ${PF:-} ]] && kill "$PF" 2>/dev/null || true
  if [[ $KEEP == 0 ]]; then
    k delete cluster "$NAME" --ignore-not-found --wait=false >/dev/null
    k delete networkpolicy "$NAME" --ignore-not-found >/dev/null
  fi
}
trap cleanup EXIT

# Same network rules as the source database, applied to the copy.
k get networkpolicy postgres -o json | python3 -c '
import json,sys
src,dst=sys.argv[1],sys.argv[2]
p=json.load(sys.stdin)
p["metadata"]={"name":dst}
p.pop("status",None)
print(json.dumps(p).replace("\""+src+"\"","\""+dst+"\""))' "$SRC" "$NAME" | k apply -f - >/dev/null

echo "== Restoring $SERVER from object store $STORE into $NAME (target: ${TARGET_TIME:-latest})"
START=$(date +%s)
k apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $NAME
  labels: { swntq.com/restore-test: "true" }
spec:
  instances: 1
  imageName: $IMAGE
  postgresUID: ${UID_:-26}
  postgresGID: ${UID_:-26}
  enableSuperuserAccess: false
  bootstrap:
    recovery:
      source: origin
      database: swntq
      owner: swntq
$( [[ -n $TARGET_TIME ]] && printf '      recoveryTarget: { targetTime: "%s" }\n' "$TARGET_TIME" )
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: { barmanObjectName: $STORE, serverName: $SERVER }
  storage: { size: $SIZE$( [[ -n $SC ]] && printf ', storageClass: %s' "$SC" ) }
  walStorage: { size: $WALSIZE$( [[ -n $SC ]] && printf ', storageClass: %s' "$SC" ) }
  inheritedMetadata:
    labels: { swntq.com/database: "true" }
YAML
k wait cluster "$NAME" --for=condition=Ready --timeout=${TIMEOUT:-60m} >/dev/null
TOOK=$(( $(date +%s) - START ))
echo "   ready after ${TOOK}s"

PASS=$(k get secret "$NAME-app" -o jsonpath='{.data.password}' | base64 -d)
k port-forward "svc/$NAME-rw" "$PORT:5432" >/dev/null 2>&1 & PF=$!
for _ in $(seq 30); do (echo > /dev/tcp/127.0.0.1/$PORT) 2>/dev/null && break; sleep 1; done
export PGPASSWORD=$PASS
OUT=$(psql "host=127.0.0.1 port=$PORT dbname=swntq user=swntq sslmode=require" -X -t -A -F ': ' <<'SQL'
SELECT 'restored up to'        AS check, coalesce(max(created_at)::text, 'empty') AS value FROM journal_entry
UNION ALL SELECT 'journal entries', count(*)::text FROM journal_entry
UNION ALL SELECT 'payments',        count(*)::text FROM payment
UNION ALL SELECT 'ledger net (must be 0)',
  coalesce(sum(CASE direction WHEN 'DEBIT' THEN amount ELSE -amount END), 0)::text FROM posting
UNION ALL SELECT 'unbalanced entries (must be 0)', count(*)::text FROM (
  SELECT entry_id FROM posting GROUP BY entry_id
  HAVING sum(CASE direction WHEN 'DEBIT' THEN amount ELSE -amount END) <> 0) x;
SQL
)
echo "$OUT"
BAD=$(echo "$OUT" | sed -n 's/^unbalanced entries (must be 0): //p')
NET=$(echo "$OUT" | sed -n 's/^ledger net (must be 0): //p')
if [[ $BAD == 0 && $NET == 0 ]]; then echo "== PASS: restore took ${TOOK}s, ledger balanced"
else echo "== FAIL: ledger check (unbalanced entries: ${BAD:-?}, net: ${NET:-?})"; exit 1; fi
[[ $KEEP == 1 ]] && echo "Copy kept: cluster $NAME (delete with: kubectl -n $NS delete cluster/$NAME networkpolicy/$NAME)"
exit 0
