// SWNTQ load test (k6). Real flows through the gateway: device-signed QR payments and history reads.
//
//   k6 run -e BASE_URL=http://127.0.0.1:18080 -e HOST=api.swntq.localhost -e RATE=200 -e DURATION=2m payments.js
//
// Setup signs in MERCHANTS merchants and CUSTOMERS customers, then a constant arrival rate of RATE iterations/second
// runs for DURATION: 80% pay a random merchant EGP 1 (signed, idempotent), 20% read payment history.
// Default: each customer links an Egypt Post account and pays from it, the only way while stored value is off; the
// backend must use the sandbox Egypt Post (built-in mock, or the simulator in deploy/compose). WALLET=true instead
// tops up SWNTQ wallets at the test post office (dev, stored value on) and pays from the wallet.
import http from 'k6/http';
import { check, fail } from 'k6';
import { sha256 } from 'k6/crypto';
import encoding from 'k6/encoding';
import exec from 'k6/execution';
import { Counter, Trend } from 'k6/metrics';

const BASE = __ENV.BASE_URL || 'http://127.0.0.1:18080';
const HOST = __ENV.HOST || 'api.swntq.localhost';
const RATE = Number(__ENV.RATE || 100);
const DURATION = __ENV.DURATION || '1m';
const MERCHANTS = Number(__ENV.MERCHANTS || 20);
const CUSTOMERS = Number(__ENV.CUSTOMERS || 200);
const PIN = '482913';
const WALLET = __ENV.WALLET === 'true';

const payments = new Counter('swntq_payments_ok');
const payLatency = new Trend('swntq_payment_ms', true);

export const options = {
  setupTimeout: '10m',
  scenarios: {
    mixed: {
      executor: 'constant-arrival-rate', rate: RATE, timeUnit: '1s', duration: DURATION,
      preAllocatedVUs: Math.max(50, RATE), maxVUs: Math.max(200, RATE * 4),
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    swntq_payment_ms: [`p(99)<${__ENV.P99_MS || 300}`],
  },
};

const json = (r) => { try { return r.json(); } catch (e) { return {}; } };
function params(token, extra) {
  const h = Object.assign({ Host: HOST, 'Content-Type': 'application/json' }, extra || {});
  if (token) h.Authorization = `Bearer ${token}`;
  return { headers: h };
}
const b64 = (buf) => encoding.b64encode(buf, 'std');
// The signed text is ASCII (method, path, key, hex digest); k6 has no TextEncoder.
const ascii = (t) => { const a = new Uint8Array(t.length); for (let i = 0; i < t.length; i++) a[i] = t.charCodeAt(i); return a.buffer; };

// WebCrypto gives ECDSA signatures as r||s; the backend expects DER (as Java and the apps produce).
function derSignature(raw) {
  const bytes = new Uint8Array(raw);
  const int = (b) => { let i = 0; while (i < b.length - 1 && b[i] === 0) i++; b = b.slice(i); return b[0] & 0x80 ? [0, ...b] : [...b]; };
  const r = int(bytes.slice(0, 32)), s = int(bytes.slice(32));
  const body = [0x02, r.length, ...r, 0x02, s.length, ...s];
  return new Uint8Array([0x30, body.length, ...body]).buffer;
}

async function newDevice() {
  const keys = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const spki = await crypto.subtle.exportKey('spki', keys.publicKey);
  const pkcs8 = await crypto.subtle.exportKey('pkcs8', keys.privateKey);
  return { publicKey: b64(spki), privateKey: b64(pkcs8) };
}

async function signIn(role) {
  const phone = '+2010' + String(10000000 + Math.floor(Math.random() * 89999999));
  const dev = await newDevice();
  const otp = json(http.post(`${BASE}/v1/auth/otp/request`, JSON.stringify({ phone }), params()));
  if (!otp.devCode) fail(`OTP request failed for ${phone}: ${JSON.stringify(otp)}`);
  const s = json(http.post(`${BASE}/v1/auth/otp/verify`, JSON.stringify({
    phone, code: otp.devCode, role, deviceName: 'k6', devicePublicKey: dev.publicKey,
  }), params()));
  if (!s.accessToken) fail(`sign-in failed: ${JSON.stringify(s)}`);
  return { phone, token: s.accessToken, privateKey: dev.privateKey };
}

export async function setup() {
  const merchants = [];
  for (let i = 0; i < MERCHANTS; i++) {
    const m = await signIn('MERCHANT');
    const r = json(http.post(`${BASE}/v1/merchant`, JSON.stringify({ name: `Load shop ${i}`, category: 'RESTAURANT' }), params(m.token)));
    const code = r.staticQrCode || (r.merchant && r.merchant.staticQrCode);
    if (!code) fail(`merchant register failed: ${JSON.stringify(r)}`);
    merchants.push(code);
  }
  const customers = [];
  for (let i = 0; i < CUSTOMERS; i++) {
    const c = await signIn('CUSTOMER');
    http.put(`${BASE}/v1/me`, JSON.stringify({ fullName: `Load customer ${i}` }), params(c.token));
    http.put(`${BASE}/v1/auth/pin`, JSON.stringify({ pin: PIN }), params(c.token));
    if (WALLET) {
      const t = json(http.post(`${BASE}/v1/dev/post-office/cash`, JSON.stringify({ amount: 2000000 }), params(c.token)));
      if (t.status !== 'ACCEPTED') fail(`top-up failed: ${JSON.stringify(t)}`);
    } else {
      // Fictional national ID (valid format) and a sandbox account number; the mock opens it with EGP 5,000.
      const nationalId = '2900101' + String(1000000 + Math.floor(Math.random() * 8999999));
      const accountNumber = '7' + String(100000000 + Math.floor(Math.random() * 899999999)).padStart(9, '0');
      const l = json(http.post(`${BASE}/v1/egypt-post/link`, JSON.stringify({ nationalId, accountNumber }), params(c.token)));
      if (l.mandateStatus !== 'ACTIVE') fail(`Egypt Post link failed: ${JSON.stringify(l)}`);
    }
    customers.push(c);
  }
  return { merchants, customers };
}

const keyCache = {};
async function keyFor(c) {
  if (!keyCache[c.phone]) {
    keyCache[c.phone] = await crypto.subtle.importKey('pkcs8', encoding.b64decode(c.privateKey, 'std'),
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  }
  return keyCache[c.phone];
}

export default async function (data) {
  const c = data.customers[exec.scenario.iterationInTest % data.customers.length];
  if (Math.random() < 0.2) {
    const r = http.get(`${BASE}${WALLET ? '/v1/wallet/transactions' : '/v1/payments'}?limit=20`, Object.assign(params(c.token), { tags: { name: 'history' } }));
    check(r, { 'history 200': (x) => x.status === 200 });
    return;
  }
  const merchantCode = data.merchants[Math.floor(Math.random() * data.merchants.length)];
  const body = JSON.stringify({ merchantCode, amount: 100, pin: PIN });
  const key = `k6-${exec.vu.idInTest}-${exec.scenario.iterationInTest}-${Date.now()}`;
  const text = `POST\n/v1/payments\n${key}\n${sha256(body, 'hex')}`;
  const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, await keyFor(c), ascii(text));
  const r = http.post(`${BASE}/v1/payments`, body,
    Object.assign(params(c.token, { 'Idempotency-Key': key, 'X-Device-Signature': b64(derSignature(sig)) }), { tags: { name: 'pay' } }));
  const ok = check(r, { 'payment 200': (x) => x.status === 200 });
  if (ok) { payments.add(1); payLatency.add(r.timings.duration); }
}
