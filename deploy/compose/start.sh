#!/usr/bin/env bash
# Starts the SWNTQ proof of concept on this machine. Safe to run again (keeps data and secrets).
#   ./start.sh            build if needed and start
#   ./start.sh --rebuild  rebuild the images from the current code first
set -euo pipefail
cd "$(dirname "$0")"
command -v docker >/dev/null || { echo "Install Docker first: https://docs.docker.com/engine/install/"; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "Docker Compose v2 is needed (docker compose ...)"; exit 1; }

if [[ ! -f .env ]]; then
  rnd() { head -c "$1" /dev/urandom | base64 | tr -d '/+=\n' | head -c "$2"; }
  ip=$( (hostname -I 2>/dev/null || true) | awk '{print $1}')
  cat > .env <<ENV
# Created by start.sh on $(date -u +%F). Keep this file private: it holds this installation's secrets.
DB_PASSWORD=$(rnd 32 32)
JWT_SECRET=$(rnd 64 64)
DATA_KEY=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
LOOKUP_PEPPER=$(rnd 48 48)
EGYPT_POST_HMAC_SECRET=$(rnd 48 48)
CONSOLE_ADMIN_EMAIL=admin@swntq.local
CONSOLE_ADMIN_PASSWORD=Poc-$(rnd 24 16)
# Address people use to reach this machine (payment links point here).
PUBLIC_URL=http://${ip:-localhost}
HTTP_PORT=80
CONSOLE_PORT=8090
SIM_PORT=8070
# Egypt Post: the simulator by default. Empty = SWNTQ's built-in mock. See README.md before using the real one.
EGYPT_POST_MODE=mock
EGYPT_POST_BASE_URL=http://epost-sim:8070
ENV
  chmod 600 .env
  echo "Created .env with new secrets."
fi

if [[ ${1:-} == --rebuild ]]; then docker compose build --pull; fi
docker compose up -d --build
set -a; . ./.env; set +a
echo
echo "Waiting for the backend (the first start runs the database setup)..."
for _ in $(seq 1 90); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:${HTTP_PORT}/v1/links/0000000000000000" || true)
  [[ $code == 404 || $code == 200 ]] && break
  sleep 4
done
cat <<MSG

SWNTQ proof of concept is running.
  Start page and apps:    ${PUBLIC_URL}:${HTTP_PORT}/
  SWNTQ console (staff):  ${PUBLIC_URL}:${CONSOLE_PORT}/   ${CONSOLE_ADMIN_EMAIL} / ${CONSOLE_ADMIN_PASSWORD}
                          (first sign-in asks you to set up an authenticator app)
  Egypt Post simulator:   ${PUBLIC_URL}:${SIM_PORT}/
Stop: docker compose down   (data is kept)    Logs: docker compose logs -f backend
MSG
