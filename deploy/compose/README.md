# SWNTQ on one machine (proof of concept)

One command brings up the whole platform on a single PC or server with Docker. No Kubernetes.

| Service | What it is | Address |
| --- | --- | --- |
| `web` | Start page, customer app and merchant app (Flutter web builds), API gateway | `http://<machine>/` |
| `backend` | Kotlin + Spring Boot API | behind `web` at `/v1/` |
| `postgres` | PostgreSQL 16 | internal only |
| `console` | SWNTQ back-office console (staff) | `http://<machine>:8090/` |
| `epost-sim` | Egypt Post simulator: the same XML API (register, payment/execute, payment/reverse) with fictional accounts | `http://<machine>:8070/` |

Stored value (SWNTQ balance, cash top-up) stays off: every payment is a debit from an Egypt Post current account.

## What you need

| | Minimum | Recommended |
| --- | --- | --- |
| CPU | 4 cores (x86-64 or ARM64) | 8 cores |
| Memory | 8 GB | 16 GB (the first build compiles Kotlin and two Flutter apps) |
| Disk | 30 GB free | 50 GB SSD |
| Network | Internet for the first build (downloads Gradle, Flutter, images) | |

Running, the stack uses about 2 to 3 GB of memory. The first build takes 20 to 40 minutes; later starts take under a minute.

- **Linux** (Ubuntu 22.04/24.04, Debian 12, RHEL 9 or similar): Docker Engine 24+ with the Compose plugin (`docker compose version` must work). Install: https://docs.docker.com/engine/install/
- **Windows 10/11 or Windows Server 2022**: Docker Desktop with the WSL 2 engine, with at least 8 GB given to WSL (Settings > Resources). Install: https://docs.docker.com/desktop/setup/install/windows-install/
- **macOS**: Docker Desktop works the same way as on Linux (`./start.sh`).

## Start it

Linux or macOS:

```bash
cd deploy/compose
./start.sh
```

Windows (PowerShell):

```powershell
cd deploy\compose
powershell -ExecutionPolicy Bypass -File .\start.ps1
```

The first run writes `deploy/compose/.env` with random passwords and keys (never commit it), builds the images, starts everything and prints the addresses and the console sign-in. Open the start page from any phone or PC on the same network.

## Try a payment in two minutes

The sign-in code is shown on screen (no SMS in the POC).

1. **Merchant app** (`/merchant/`): sign in with `01012345678`, register a shop, type an amount and press Charge. A QR appears.
2. **Customer app** (`/customer/`, ideally on a phone): sign in with `01198765432`, link an Egypt Post account with national ID `29001011234567`, then choose account `1234567890`.
3. Scan the QR (or paste the code), approve, and the merchant screen turns green.
4. Open the simulator (`:8070`): the account balance went down and the transaction shows the SWNTQ fee.

Also try: create a payment link in the merchant website (`/merchant/?view=office`, Payment links) and open it in the customer app; pay EGP 13.13 to see a decline from Egypt Post.

Simulator accounts (fictional):

| National ID | Account | Balance |
| --- | --- | --- |
| 29001011234567 | 1234567890 (current) | EGP 5,000 |
| 29001011234567 | 1234567891 (savings, refused for payments) | |
| 29505051234561 | 2233445566 (current) | EGP 200,000 |
| 28501011234567 | 5555666677 (current) | EGP 0 |

Add money or new customers on the simulator page. Special amounts: EGP 13.13 is declined, EGP 99.99 waits 30 seconds (a timeout, so SWNTQ reverses it).

Automatic check of the whole loop (needs Python 3 and `pip install cryptography`):

```bash
python3 smoke.py http://localhost
```

## Back-office console

Open `http://<machine>:8090/` and sign in with the email and password that `start.sh` printed (also in `.env`). The first sign-in asks for a new password and an authenticator app (Google Authenticator, Microsoft Authenticator or similar). Fee changes need a second admin: add one under Staff.

The console has its own port so you can keep it off the public network: block port 8090 on the firewall, or set `CONSOLE_PORT=127.0.0.1:8090` in `.env`.

## Egypt Post: simulator, built-in mock, or the real Post

Set in `.env`, then run `docker compose up -d` again.

| Mode | `.env` | Notes |
| --- | --- | --- |
| Simulator (default) | `EGYPT_POST_MODE=mock`<br>`EGYPT_POST_BASE_URL=http://epost-sim:8070` | Real XML calls to the simulator container. Payouts and statements show as not available, because Egypt Post has no API for them yet. |
| Built-in mock | `EGYPT_POST_MODE=mock`<br>`EGYPT_POST_BASE_URL=` | No HTTP calls. Everything works, including daily settlement and payouts, with made-up results. |
| Real Egypt Post | `EGYPT_POST_MODE=live`<br>`EGYPT_POST_BASE_URL=https://<address Egypt Post gives you>` | Then in the console: Integrations > Egypt Post, check the path (default `/enpo/swntq`), enter the keys, press Test connection. Needs a network route to Egypt Post's private API. |

The URL is only used the first time the integration is created; after that, change it in the console (Integrations > Egypt Post).

## Day to day

```bash
docker compose ps                 # what is running
docker compose logs -f backend    # backend log
docker compose stop               # stop, keep data
./start.sh                        # start again
./start.sh --rebuild              # after pulling new code (Windows: .\start.ps1 -Rebuild)
docker compose down -v            # delete everything, including the database
```

Back up the database: `docker compose exec postgres pg_dump -U swntq swntq > swntq.sql`.

## Limits of the POC

- Plain HTTP. Put it behind HTTPS (a reverse proxy with a certificate) before anyone outside your network uses it; phones need HTTPS for the camera on anything but `localhost`, so on a phone paste the code if the scanner does not open.
- No SMS: the sign-in code is shown on screen (`OTP_DEV_ECHO=true`). Never use this setting with real customers.
- One copy of everything: no high availability. Production runs on Kubernetes (see `deploy/README.md`).
- ETA e-receipts need a merchant's ETA credentials (preprod) and internet access to the ETA.
