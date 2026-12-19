#!/usr/bin/env bash
# Runs the k6 load test as a Job inside the cluster, against the gateway's own service (no port-forward in the way).
#   deploy/loadtest/run-in-cluster.sh RATE DURATION [MERCHANTS] [CUSTOMERS]
# Deploy with values-loadtest.yaml on top of values-dev.yaml first (lifts the per-address limits).
set -euo pipefail
cd "$(dirname "$0")"
RATE=${1:-200}; DURATION=${2:-2m}; MERCHANTS=${3:-50}; CUSTOMERS=${4:-500}
SVC=$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=swntq -o jsonpath='{.items[0].metadata.name}')
kubectl create namespace loadtest --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n loadtest create configmap k6-script --from-file=payments.js --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n loadtest delete job k6 --ignore-not-found >/dev/null
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata: { name: k6, namespace: loadtest }
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: k6
          image: grafana/k6:1.6.0
          imagePullPolicy: IfNotPresent
          args: [run, --no-usage-report, --summary-trend-stats, "avg,med,p(95),p(99),max", /scripts/payments.js]
          env:
            - { name: BASE_URL, value: "http://$SVC.envoy-gateway-system.svc.cluster.local" }
            - { name: HOST, value: api.swntq.localhost }
            - { name: RATE, value: "$RATE" }
            - { name: DURATION, value: "$DURATION" }
            - { name: MERCHANTS, value: "$MERCHANTS" }
            - { name: CUSTOMERS, value: "$CUSTOMERS" }
            - { name: P99_MS, value: "${P99_MS:-300}" }
          volumeMounts: [ { name: scripts, mountPath: /scripts } ]
      volumes: [ { name: scripts, configMap: { name: k6-script } } ]
YAML
echo "k6 running: $RATE/s for $DURATION ($MERCHANTS merchants, $CUSTOMERS customers)"
kubectl -n loadtest wait --for=condition=complete --timeout=60m job/k6 || true
kubectl -n loadtest logs job/k6 | sed -n '/TOTAL RESULTS/,$p'
