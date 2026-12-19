# SWNTQ back-office console

Internal web console for SWNTQ staff to run Egypt Post and every later integration (ETA e-receipts, other
gateways, an Odoo connector): switch an integration on or off, choose sandbox or live, edit settings, set
and rotate keys, test the connection, read the call log, manage Egypt Post fees, settlement and prefunding,
approve changes, read the audit log and manage staff. See `docs/admin-console.md` for the design.

React 19 + TypeScript + Vite. Three runtime dependencies (react, react-dom, qrcode-generator), pinned.

```
npm ci
npm run dev          # http://localhost:5173, API proxied to a backend on :8080
npm run build        # dist/ for production (Dockerfile + nginx.conf.template)
npm run build:demo   # dist-demo/ with a built-in test backend (src/demo.ts), for the browser demo
```

Local sign-in: start the backend with `SWNTQ_CONSOLE_BOOTSTRAP_EMAIL` and `SWNTQ_CONSOLE_BOOTSTRAP_PASSWORD`
set; the first sign-in asks for a new password and sets up an authenticator app.
