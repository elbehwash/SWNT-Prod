# SWNTQ proof of concept on one machine

Everything on one computer (for example a Dell OptiPlex 5060 with 16-32 GB RAM and an SSD), Ubuntu Server 24.04,
single-node k3s. One copy of each service, Egypt Post simulated, plain HTTP, throwaway secrets: for demos and
testing only, never for real customers or money.

```bash
git clone -b claude/project-thread-ftctfa https://github.com/elbehwash/SWNTQ.git && cd SWNTQ
deploy/poc/install.sh
```

The script installs k3s, Helm, Docker, Java 21 and Flutter, builds the images, installs the gateway and database
operator, deploys the chart with `values-poc.yaml`, and runs six checks. It prints:

- the merchant website `http://office.<ip-with-dashes>.sslip.io/?view=office` (and the web POS at `/`),
- the API address for the mobile apps, `http://api.<ip-with-dashes>.sslip.io`,
- the staff console `http://admin.<ip-with-dashes>.sslip.io:8090` with the first admin's one-time password.

The console API answers 404 on port 80; only the port 8090 gateway serves it. Keep the PoC machine on a trusted LAN.

Tested 14 Dec 2026 on a single-node k3s: all pods running, checks pass, console first sign-in with password change and
authenticator enrolment works, integrations and audit log load.
Step-by-step guide (Claude Doc): see the link in the project's PoC thread message.
