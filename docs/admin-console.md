# Back-office console for integrations

A web console where SWNTQ staff manage Egypt Post and every integration that comes later, without a
redeploy. Code: `apps/admin-console` (web), `backend/.../console` (sign-in, staff, audit) and
`backend/.../integrations` (registry, settings, keys, approvals). Database: `V7__admin_console.sql`.

## What staff can do

| Area | What | Who |
| --- | --- | --- |
| Overview | Health of each integration, calls in the last 24 hours, success rate, 95th percentile time | everyone |
| Switch on / off | Stops every call both ways at once (in-app payments, payouts, post-office top-ups). Off is immediate; on while live needs a second admin | admin |
| Sandbox / live | Which environment is in use. Always needs a second admin, and is refused while that environment lacks a required setting or key | admin |
| Settings | Form built from the integration's own field list (URL, timeout, circuit breaker…). Sandbox applies at once, live needs a second admin | admin |
| Keys | Set or rotate secrets. Stored encrypted, never shown again; a fingerprint identifies them. A rotated inbound key keeps working for its grace period (24 h for Egypt Post) | admin |
| Test connection | Checks keys and calls the partner's health endpoint for sandbox or live. Moves no money | operator |
| Call log | Every call to the partner with result, time and reference; request and answer with national IDs, account and phone numbers and keys masked | everyone |
| Fees | Egypt Post and merchant fee table; a new price is a new line starting in the future | admin |
| Settlement | Daily reports sent to Egypt Post, expected bank transfer (T+1), open differences and closing them | operator |
| Prefund | Balance of SWNTQ's Egypt Post account against one day of debits | everyone |
| Approvals | Proposals with a before/after table and the reason; the proposer cannot approve; expires after 24 h | admin |
| Audit log | Every sign-in and action, append-only and hash-chained, with a chain check | everyone |
| Staff | Add people with a one-time password, change roles, disable, reset a lost authenticator | admin |

Roles: **viewer** reads, **operator** also runs day-to-day jobs, **admin** also changes configuration and approves.

## Security

- Sign-in: email + password (Argon2id, 12+ characters) + authenticator app (TOTP, RFC 6238). A code cannot be
  reused. 5 failures lock the account for 15 minutes. Unknown emails take as long as known ones.
- Sessions: 15-minute access token kept in memory only, renewed while active; 30 minutes idle or 8 hours in
  total ends the session. Sign-out, disabling a person or changing their role ends their sessions at once.
- Console staff are separate from app users: an app token cannot open the console, and admins cannot sign
  in through the apps.
- Keys are AES-256-GCM encrypted with their own key (`swntq.security.config-key`, from Vault), bound to their
  integration, environment and name. Pending key changes are encrypted too. Nothing returns a key in clear.
- Maker-checker: anything that touches live money needs two admins. Switching off is the exception, so an
  incident can be stopped by one person.
- Audit: append-only (the database refuses UPDATE and DELETE) and hash-chained, so a row changed by someone
  with database rights is detected by "Check the chain".
- Network: serve the console only on the internal network. Its nginx forwards only `/v1/admin/` and
  `/v1/console-auth/`; the **public ingress must block those two paths** so the console API is not reachable
  from the internet. Strict CSP, no framing, no third-party scripts or fonts.

## Adding an integration

Implement `com.swntq.integrations.Integration` as a Spring bean: key, name, category, the list of settings
and keys (`FieldSpec`), `health()` and `testConnection()`. At start-up it is registered and its defaults
seeded; the console shows it with forms, keys, approvals and audit without any change to the web app. Read
configuration with `IntegrationStore.config(key)` on each call (5-second cache), so approved changes reach
every pod within seconds. `EtaReceiptsIntegration` is a short example.

## Egypt Post specifics

- Sandbox with no API URL uses SWNTQ's built-in mock, only where the server runs with
  `swntq.rails.egypt-post.mode=mock`. Production runs with `mode=live`, where the mock does not exist.
- Values the server was started with (`EGYPT_POST_BASE_URL`, `EGYPT_POST_HMAC_SECRET`, timeouts) become the
  first stored values, so existing deployments keep working; from then on the console is the source.
- The HTTP adapter for Egypt Post's real endpoint has its signed health check; the money calls are written
  once Egypt Post publishes its endpoint (`docs/egypt-post-api.md`).

## First admin

Start the backend once with `SWNTQ_CONSOLE_BOOTSTRAP_EMAIL` and `SWNTQ_CONSOLE_BOOTSTRAP_PASSWORD` (from
Vault). It is created only when no console user exists. At first sign-in that person sets a new password and
their authenticator, then adds the others from Staff. Keep at least two admins so changes can be approved.
