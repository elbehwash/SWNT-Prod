# Security review, 19 December 2026

An internal review of the backend, gateway, chart and pipelines before go-live. It is not a substitute for the
external penetration test on the go-live checklist; it is what to fix first so that test finds less.

## Fixed in this review

| # | Finding | Severity | Fix |
|---|---|---|---|
| 1 | The client address came from the **left** end of `X-Forwarded-For` (Spring "framework" strategy, and the console's own `clientIp`). A client could send its own header and pick any address, so the per-address limits on sign-in codes (SMS pumping) and anonymous calls, and the console's sign-in lockout and audit address, could be dodged or falsified. | High | `server.forward-headers-strategy: native`: Tomcat reads the header from the right and stops at the first address that is not one of our proxies. Console uses the resolved address. Checked by hand: four requests with different spoofed left-hand addresses from one real client hit the limit of 2 on the third. |
| 2 | Database errors inside an Egypt Post call counted as Egypt Post failures and opened the circuit breaker, blocking every payment for 30 s. Under load this turned a busy pool into a full outage (a denial of service anyone could trigger with traffic). | High | `RailClient` returns "busy, try again" for our own database errors without tripping the breaker. |
| 3 | The mock Egypt Post debit needed a second database connection while the payment held its first, so the pool deadlocked under load. | Medium (test path, same shape could hit a real adapter) | Fee read on the request thread and passed in. Pool default raised to 40 with sizing guidance. |
| 4 | Calls Egypt Post has no endpoint for yet tripped the breaker. | Medium | Reported as unsupported; breaker untouched. |
| 5 | Sign-in codes were stored as plain SHA-256 of phone and code. Six digits are few, so a copy of the table would give away live codes. | Low | Keyed hash (HMAC with the lookup pepper from Vault). |
| 6 | Test switches (`OTP_DEV_ECHO`, device signatures off) could be left on with real money. | Medium | The backend refuses to start with either when Egypt Post mode is `live`. |
| 7 | Duplicate `app.kubernetes.io/instance` labels in chart templates. | Low | Fixed; every environment passes strict schema validation in CI. |

## Checked and fine

- **SQL**: all queries are parameterised. The few `$where` / `$cols` interpolations are constants in code, never input.
- **Tokens**: HS256 access tokens, 15 minutes, secret at least 32 bytes; refresh tokens stored hashed, rotated on use,
  and reuse of an old one now signs the phone out and revokes all its tokens.
- **Passwords and PINs**: Argon2 (console staff, POS staff PINs). Console sign-in needs an authenticator code.
- **Money-moving calls**: signed by a key that stays on the phone; idempotency keys on every payment and debit.
- **Roles**: console viewer / operator / admin enforced by path; fee rule changes need a second admin to approve.
  POS endpoints check the staff member's shop and role.
- **Egypt Post inbound calls**: HMAC over timestamp, method, path and body, compared in constant time, stale
  timestamps refused, and only Egypt Post's source addresses allowed (required in prod). Mutual TLS is ready at the
  gateway but off until Egypt Post's client CA arrives (below).
- **Personal data**: national IDs encrypted (AES-256) with a separate keyed lookup hash; screens show the last 4 digits.
- **Daily report CSV**: fields quoted and leading `= + - @` defused, so it is safe to open in Excel.
- **Management port** (health, metrics) is separate and not routed by the gateway.
- **Headers**: HSTS, nosniff, no-store, no-referrer; `Server` and `X-Powered-By` removed at the gateway.
- **Images**: Trivy scan, SBOM and cosign signature in CI; Kyverno refuses unsigned images in prod.

## Open: needs a decision or someone outside the code

1. **External penetration test** of the apps, API and console before pilot (checklist owner).
2. **Partner mTLS**: load Egypt Post's client CA (ConfigMap `egypt-post-client-ca`) and set `gateway.partner.mtls.enabled: true`.
3. **Vault**: real keys for JWT, data key, lookup pepper, config key; rotate anything that was ever in a shared file.
4. **WAF**: off by default; turn on `gateway.waf` in detection-only mode, then switch to blocking after two weeks of clean logs.
5. **Proxy ranges**: Tomcat trusts private address ranges as proxies. In the one-machine POC, LAN clients are in those
   ranges, so per-address limits there are best effort. In the cluster, narrow them with
   `SERVER_TOMCAT_REMOTEIP_INTERNAL_PROXIES` if the pod network is wider than needed.
6. **Mobile**: certificate pinning and root/jailbreak checks in the Flutter apps are not built yet.
7. **Replay of Egypt Post calls inside the timestamp window** is harmless today because every call carries a unique
   reference that is processed once; keep it that way for any new partner endpoint.
