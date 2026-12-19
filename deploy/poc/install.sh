#!/usr/bin/env bash
# SWNTQ proof of concept on ONE machine running Ubuntu Server 24.04.
# Run from the repository root as a normal user that can use sudo:   deploy/poc/install.sh
# Takes 30-60 minutes the first time (downloads and builds). Safe to run again.
#   POC_IP=192.168.1.50 deploy/poc/install.sh     use this address instead of the detected one
#   SKIP_BUILD=1 deploy/poc/install.sh            reuse the images already built
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
EG_VERSION=v1.10.1
CNPG_VERSION=1.31.0
IP=${POC_IP:-$(hostname -I | awk '{print $1}')}
DOMAIN=${POC_DOMAIN:-$(echo "$IP" | tr . -).sslip.io}     # api.192-168-1-50.sslip.io resolves to 192.168.1.50
API_HOST=api.$DOMAIN
WEB_HOST=office.$DOMAIN
ADMIN_HOST=admin.$DOMAIN                                       # staff console, on port 8090 only
step() { printf '\n== %s\n' "$*"; }

step "1/7 System packages"
sudo apt-get update -qq
sudo apt-get install -y -qq curl git unzip xz-utils zip openjdk-21-jdk-headless docker.io postgresql-client >/dev/null

step "2/7 Kubernetes (k3s, single node) and Helm"
if ! command -v k3s >/dev/null; then
  curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="--disable traefik --write-kubeconfig-mode 600" sh -
fi
mkdir -p ~/.kube && sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config && sudo chown "$(id -u):$(id -g)" ~/.kube/config
export KUBECONFIG=~/.kube/config
command -v helm >/dev/null || curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
kubectl wait node --all --for=condition=Ready --timeout=180s

if [[ ${SKIP_BUILD:-0} != 1 ]]; then
  step "3/7 Flutter (for the merchant website and POS)"
  if ! command -v flutter >/dev/null; then
    [[ -d ~/flutter ]] || git clone --depth 1 -b stable https://github.com/flutter/flutter.git ~/flutter
    export PATH="$HOME/flutter/bin:$PATH"
  fi
  flutter --version | head -1

  step "4/7 Building the SWNTQ images"
  (cd "$ROOT/backend" && ./gradlew --no-daemon -q bootJar && sudo docker build -q -t swntq/backend:poc .)
  (cd "$ROOT/apps/merchant" && flutter pub get >/dev/null && \
    flutter build web --release --no-web-resources-cdn --csp --dart-define=API_BASE_URL=)
  sudo docker build -q -f "$ROOT/deploy/images/backoffice-web/Dockerfile" -t swntq/backoffice-web:poc "$ROOT"
  sudo docker build -q -t swntq/admin-console:poc "$ROOT/apps/admin-console"
fi
for img in swntq/backend:poc swntq/backoffice-web:poc swntq/admin-console:poc; do
  sudo docker save "$img" | sudo k3s ctr -n k8s.io images import - >/dev/null
done

step "5/7 Gateway and database operator"
kubectl apply --server-side --force-conflicts -f "https://github.com/envoyproxy/gateway/releases/download/$EG_VERSION/install.yaml" >/dev/null
kubectl -n envoy-gateway-system rollout status deploy/envoy-gateway --timeout=300s
kubectl apply --server-side --force-conflicts -f "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG_VERSION/cnpg-$CNPG_VERSION.yaml" >/dev/null
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s
kubectl apply -f "$ROOT/deploy/poc/platform.yaml" >/dev/null

step "6/7 SWNTQ"
helm upgrade --install swntq "$ROOT/deploy/helm/swntq" -n swntq \
  -f "$ROOT/deploy/helm/swntq/values-poc.yaml" \
  --set gateway.hostnames.api="$API_HOST" --set gateway.hostnames.web="$WEB_HOST" --set console.hostname="$ADMIN_HOST" \
  --wait --timeout 15m

step "7/7 Checks"
sleep 5
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
check() { if [[ "$2" == "$3" ]]; then echo "  ok    $1"; else echo "  FAIL  $1 (got $2, want $3)"; fi; }
check "API answers and asks for a login"  "$(code http://$API_HOST/v1/me)" 401
check "Internal pages are hidden"         "$(code http://$API_HOST/actuator/health)" 404
check "Back office website loads"         "$(code http://$WEB_HOST/)" 200
check "Staff console loads on port 8090"  "$(code http://$ADMIN_HOST:8090/)" 200
check "Console API is not on port 80"     "$(code http://$API_HOST/v1/console-auth/me)" 404
OTP=$(curl -s -X POST -H 'Content-Type: application/json' -d '{"phone":"+201000000001"}' "http://$API_HOST/v1/auth/otp/request")
check "Sign-in code can be requested"     "$(grep -c devCode <<<"$OTP")" 1

ADMIN_PW=$(kubectl -n swntq get secret swntq-console-bootstrap -o jsonpath='{.data.CONSOLE_BOOTSTRAP_PASSWORD}' | base64 -d)
cat <<MSG

SWNTQ PoC is running on this machine.
  Merchant website (back office):  http://$WEB_HOST/?view=office
  POS in the browser:               http://$WEB_HOST/
  API for the mobile apps:          http://$API_HOST
  Staff console (Egypt Post etc.):  http://$ADMIN_HOST:8090
      first sign-in: admin@swntq.local / $ADMIN_PW
      (you choose a new password and scan a QR code with an authenticator app)
Sign-in codes are shown on the app screen (no SMS in the PoC). Egypt Post is simulated:
paying EGP 13.13 is declined, EGP 99.99 times out, any other amount is approved.
Status:   kubectl -n swntq get pods
MSG
