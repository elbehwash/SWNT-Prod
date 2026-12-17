#!/usr/bin/env bash
# Builds the SWNTQ images for the local cluster (tag :dev). CI builds the same Dockerfiles, then scans and signs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
(cd "$ROOT/backend" && ./gradlew --no-daemon -q bootJar && docker build -t swntq/backend:dev .)
if command -v flutter >/dev/null; then
  (cd "$ROOT/apps/merchant" && flutter build web --release --no-web-resources-cdn --csp --no-wasm-dry-run --dart-define=API_BASE_URL=)
  docker build -f "$ROOT/deploy/images/backoffice-web/Dockerfile" -t swntq/backoffice-web:dev "$ROOT"
else
  echo "flutter not found: skipping the back office web image" >&2
fi
