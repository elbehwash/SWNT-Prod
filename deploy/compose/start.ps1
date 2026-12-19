# Starts the SWNTQ proof of concept on Windows (Docker Desktop). Safe to run again (keeps data and secrets).
#   .\start.ps1            build if needed and start
#   .\start.ps1 -Rebuild   rebuild the images from the current code first
param([switch]$Rebuild)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'Install Docker Desktop first: https://docs.docker.com/desktop/setup/install/windows-install/' }

function Rnd([int]$n) {
  $bytes = New-Object byte[] 64; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  ([Convert]::ToBase64String($bytes) -replace '[/+=]', '').Substring(0, $n)
}

if (-not (Test-Path .env)) {
  $key = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($key)
  $ip = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.InterfaceAlias -notlike '*vEthernet*' } | Select-Object -First 1).IPAddress
  if (-not $ip) { $ip = 'localhost' }
  @"
# Created by start.ps1 on $(Get-Date -Format yyyy-MM-dd). Keep this file private: it holds this installation's secrets.
DB_PASSWORD=$(Rnd 32)
JWT_SECRET=$(Rnd 64)
DATA_KEY=$([Convert]::ToBase64String($key))
LOOKUP_PEPPER=$(Rnd 48)
EGYPT_POST_HMAC_SECRET=$(Rnd 48)
CONSOLE_ADMIN_EMAIL=admin@swntq.local
CONSOLE_ADMIN_PASSWORD=Poc-$(Rnd 16)
# Address people use to reach this machine (payment links point here).
PUBLIC_URL=http://$ip
HTTP_PORT=80
CONSOLE_PORT=8090
SIM_PORT=8070
# Egypt Post: the simulator by default. Empty = SWNTQ's built-in mock. See README.md before using the real one.
EGYPT_POST_MODE=mock
EGYPT_POST_BASE_URL=http://epost-sim:8070
"@ | Set-Content -Encoding ascii .env
  Write-Host 'Created .env with new secrets.'
}

if ($Rebuild) { docker compose build --pull }
docker compose up -d --build
if ($LASTEXITCODE -ne 0) { throw 'docker compose failed' }

$envs = @{}; Get-Content .env | Where-Object { $_ -match '^[A-Z_]+=' } | ForEach-Object { $k, $v = $_ -split '=', 2; $envs[$k] = $v }
Write-Host "`nWaiting for the backend (the first start runs the database setup)..."
for ($i = 0; $i -lt 90; $i++) {
  try { Invoke-WebRequest -UseBasicParsing "http://localhost:$($envs.HTTP_PORT)/v1/links/0000000000000000" | Out-Null; break }
  catch { if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { break } }
  Start-Sleep 4
}
Write-Host @"

SWNTQ proof of concept is running.
  Start page and apps:    $($envs.PUBLIC_URL):$($envs.HTTP_PORT)/
  SWNTQ console (staff):  $($envs.PUBLIC_URL):$($envs.CONSOLE_PORT)/   $($envs.CONSOLE_ADMIN_EMAIL) / $($envs.CONSOLE_ADMIN_PASSWORD)
                          (first sign-in asks you to set up an authenticator app)
  Egypt Post simulator:   $($envs.PUBLIC_URL):$($envs.SIM_PORT)/
Stop: docker compose down   (data is kept)    Logs: docker compose logs -f backend
"@
