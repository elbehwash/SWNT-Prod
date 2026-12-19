#!/usr/bin/env bash
# One command to a running SWNTQ on a local Kubernetes cluster (kind).
#   deploy/local/up.sh            create the cluster (if needed), install the platform, build and deploy SWNTQ
#   deploy/local/up.sh --no-build skip building images (use what is already in the local Docker)
#   CLUSTER_TOOL=k3s deploy/local/up.sh   use a k3s server already running on this machine (see k3s.md)
# Needs: docker, kind (or k3s), kubectl, helm; for images: a JDK 21 (backend) and Flutter (back office web).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLUSTER=swntq
CLUSTER_TOOL=${CLUSTER_TOOL:-kind}
EG_VERSION=v1.10.1          # Envoy Gateway
CNPG_VERSION=1.31.0         # CloudNativePG operator
BUILD=1; [[ "${1:-}" == "--no-build" ]] && BUILD=0

step() { printf '\n== %s\n' "$*"; }

if [[ $BUILD == 1 ]]; then
  step "Building images"
  "$ROOT/deploy/local/build-images.sh"
fi

if [[ $CLUSTER_TOOL == kind ]]; then
  if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
    step "Creating kind cluster '$CLUSTER'"
    kind create cluster --config "$ROOT/deploy/local/kind-config.yaml" --wait 120s
  fi
  kubectl config use-context "kind-$CLUSTER" >/dev/null
  load() { kind load docker-image "$1" --name "$CLUSTER" >/dev/null; }
else
  export KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
  kubectl get nodes >/dev/null
  load() { docker save "$1" | k3s ctr -n k8s.io images import - >/dev/null; }
fi

step "Loading images into the cluster"
# Our images always; third-party images only if present locally (otherwise the nodes pull them).
IMAGES=(swntq/backend:dev swntq/backoffice-web:dev
  "ghcr.io/cloudnative-pg/cloudnative-pg:$CNPG_VERSION" postgres:17 valkey/valkey:8.1 apache/kafka:4.1.1
  "envoyproxy/gateway:$EG_VERSION" envoyproxy/envoy:distroless-v1.40.2 envoyproxy/ratelimit:a7a61514)
for img in "${IMAGES[@]}"; do
  if docker image inspect "$img" >/dev/null 2>&1; then load "$img"; echo "  loaded $img"; fi
done

step "Installing Envoy Gateway $EG_VERSION"
kubectl apply --server-side --force-conflicts -f "https://github.com/envoyproxy/gateway/releases/download/$EG_VERSION/install.yaml" >/dev/null
kubectl -n envoy-gateway-system rollout status deploy/envoy-gateway --timeout=180s

step "Installing CloudNativePG $CNPG_VERSION"
kubectl apply --server-side --force-conflicts -f "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG_VERSION/cnpg-$CNPG_VERSION.yaml" >/dev/null
# Use a preloaded operator image when there is one (offline machines); otherwise the node pulls it as usual.
kubectl -n cnpg-system patch deploy cnpg-controller-manager --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"IfNotPresent"}]' >/dev/null
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=180s

step "Platform settings (gateway class, namespaces)"
kubectl apply -f "$ROOT/deploy/local/platform.yaml"

WEB=false
docker image inspect swntq/backoffice-web:dev >/dev/null 2>&1 && WEB=true
step "Deploying SWNTQ (web back office: $WEB)"
helm upgrade --install swntq "$ROOT/deploy/helm/swntq" -n swntq \
  -f "$ROOT/deploy/helm/swntq/values-dev.yaml" --set web.enabled=$WEB --wait --timeout 10m

step "Ready"
kubectl -n swntq get pods -o wide
echo
echo "Smoke test:  deploy/local/smoke.sh"
echo "Open the API from this machine:  kubectl -n envoy-gateway-system port-forward svc/\$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=swntq -o name | cut -d/ -f2) 8088:80"
