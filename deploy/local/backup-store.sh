#!/usr/bin/env bash
# Local backups for the dev cluster: the CloudNativePG Barman Cloud plugin plus a small S3 store (SeaweedFS).
# Production uses the same plugin with cert-manager, and Ceph RGW or MinIO on separate storage hosts (see deploy/backup/README.md).
#   deploy/local/backup-store.sh        install both, then: helm upgrade ... --set postgres.backup.enabled=true
# Offline machines: images found in the local Docker are loaded into the cluster first.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PLUGIN_VERSION=v0.16.0
CLUSTER_TOOL=${CLUSTER_TOOL:-kind}
NS=swntq

if [[ $CLUSTER_TOOL == kind ]]; then
  kubectl config use-context kind-swntq >/dev/null
  load() { kind load docker-image "$1" --name swntq >/dev/null; }
else
  export KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
  load() { docker save "$1" | k3s ctr -n k8s.io images import - >/dev/null; }
fi
for img in "ghcr.io/cloudnative-pg/plugin-barman-cloud:$PLUGIN_VERSION" \
           "ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:$PLUGIN_VERSION" \
           mirror.gcr.io/chrislusf/seaweedfs:4.57; do
  if docker image inspect "$img" >/dev/null 2>&1; then load "$img"; echo "  loaded $img"; fi
done

echo "== Barman Cloud plugin $PLUGIN_VERSION"
MANIFEST=$(mktemp)
curl -fsSL -o "$MANIFEST" "https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/$PLUGIN_VERSION/manifest.yaml"
if kubectl get crd certificates.cert-manager.io >/dev/null 2>&1; then
  kubectl apply --server-side --force-conflicts -f "$MANIFEST" >/dev/null
else
  # No cert-manager on a laptop: drop its resources and make the two TLS secrets here.
  awk 'BEGIN{RS="\n---\n"; ORS="\n---\n"} !/apiVersion: cert-manager.io\/v1/' "$MANIFEST" > "$MANIFEST.nocm"
  mv "$MANIFEST.nocm" "$MANIFEST"
  kubectl apply --server-side --force-conflicts -f "$MANIFEST" >/dev/null
  if ! kubectl -n cnpg-system get secret barman-cloud-server-tls >/dev/null 2>&1; then
    tmp=$(mktemp -d)
    for side in server client; do
      cn=barman-cloud; [[ $side == client ]] && cn=barman-cloud-client
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 \
        -subj "/CN=$cn" -addext "subjectAltName=DNS:$cn" \
        -addext "extendedKeyUsage=$([[ $side == server ]] && echo serverAuth || echo clientAuth)" \
        -keyout "$tmp/$side.key" -out "$tmp/$side.crt" 2>/dev/null
      kubectl -n cnpg-system create secret generic "barman-cloud-$side-tls" --type=kubernetes.io/tls \
        --from-file=tls.crt="$tmp/$side.crt" --from-file=tls.key="$tmp/$side.key" --from-file=ca.crt="$tmp/$side.crt" >/dev/null
    done
    rm -rf "$tmp"
  fi
fi
kubectl -n cnpg-system patch deploy barman-cloud --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"IfNotPresent"}]' >/dev/null
kubectl -n cnpg-system rollout status deploy/barman-cloud --timeout=180s
rm -f "$MANIFEST"

echo "== Local S3 store (SeaweedFS) in namespace backup-store"
kubectl apply -f "$ROOT/deploy/local/backup-store.yaml" >/dev/null
# One access key, shared by the store and the database namespace. Generated once, kept on re-runs.
if ! kubectl -n backup-store get secret s3-identities >/dev/null 2>&1; then
  KEY=swntq$(openssl rand -hex 6); SECRET=$(openssl rand -hex 24)
  kubectl -n backup-store create secret generic s3-identities --from-literal=s3.json="$(cat <<JSON
{"identities":[{"name":"swntq-backup","credentials":[{"accessKey":"$KEY","secretKey":"$SECRET"}],"actions":["Admin:swntq-pg-backups","Read:swntq-pg-backups","Write:swntq-pg-backups","List:swntq-pg-backups","Tagging:swntq-pg-backups"]}]}
JSON
)" >/dev/null
  kubectl -n "$NS" create secret generic swntq-backup-s3 \
    --from-literal=ACCESS_KEY_ID="$KEY" --from-literal=ACCESS_SECRET_KEY="$SECRET" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi
kubectl -n backup-store rollout status statefulset/s3 --timeout=180s
echo
echo "Backups ready. Turn them on:"
echo "  helm upgrade swntq deploy/helm/swntq -n swntq -f deploy/helm/swntq/values-dev.yaml --reuse-values --set postgres.backup.enabled=true"
