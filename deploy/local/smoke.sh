#!/usr/bin/env bash
# Smoke test through the real entry point (Envoy gateway -> API -> Postgres), plus checks that
# internal endpoints are NOT reachable from outside.
set -euo pipefail
NS=envoy-gateway-system
SVC=$(kubectl -n $NS get svc -l gateway.envoyproxy.io/owning-gateway-name=swntq -o jsonpath='{.items[0].metadata.name}')
kubectl -n $NS port-forward "svc/$SVC" 18080:80 >/dev/null 2>&1 &
PF=$!; trap 'kill $PF 2>/dev/null' EXIT
for _ in $(seq 30); do curl -s -o /dev/null http://127.0.0.1:18080 && break; sleep 1; done
API=(-s -H "Host: api.swntq.localhost" -H "Content-Type: application/json")
pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok    $1"; pass=$((pass+1)); else echo "  FAIL  $1 (got $2, want $3)"; fail=$((fail+1)); fi; }

PHONE="+2010$(shuf -i 10000000-99999999 -n1)"
OTP=$(curl "${API[@]}" -X POST http://127.0.0.1:18080/v1/auth/otp/request -d "{\"phone\":\"$PHONE\"}")
CODE=$(echo "$OTP" | sed -n 's/.*"devCode":"\([0-9]*\)".*/\1/p')
check "OTP request through the gateway" "$([[ -n $CODE ]] && echo yes || echo no)" yes
KEY=$(openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl ec -pubout -outform DER 2>/dev/null | base64 -w0)
SIGNIN=$(curl "${API[@]}" -X POST http://127.0.0.1:18080/v1/auth/otp/verify \
  -d "{\"phone\":\"$PHONE\",\"code\":\"$CODE\",\"role\":\"CUSTOMER\",\"deviceName\":\"smoke\",\"devicePublicKey\":\"$KEY\"}")
TOKEN=$(echo "$SIGNIN" | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p')
check "Sign-in returns a token" "$([[ -n $TOKEN ]] && echo yes || echo no)" yes
check "Profile with the token" "$(curl "${API[@]}" -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18080/v1/me)" 200
check "Profile without a token is refused" "$(curl "${API[@]}" -o /dev/null -w '%{http_code}' http://127.0.0.1:18080/v1/me)" 401
check "Actuator is not reachable from outside" "$(curl "${API[@]}" -o /dev/null -w '%{http_code}' http://127.0.0.1:18080/actuator/health)" 404
check "Egypt Post partner API is not on the public route" "$(curl "${API[@]}" -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:18080/partner/egypt-post/lookup)" 404
check "Unknown host is refused" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' http://127.0.0.1:18080/v1/me)" 404
if kubectl -n swntq get deploy swntq-web >/dev/null 2>&1; then
  check "Back office website" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: office.swntq.localhost' http://127.0.0.1:18080/)" 200
  check "Back office calls the API on its own origin" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: office.swntq.localhost' http://127.0.0.1:18080/v1/me)" 401
fi
echo; echo "$pass passed, $fail failed"; [[ $fail == 0 ]]
