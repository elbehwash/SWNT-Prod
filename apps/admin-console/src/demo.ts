// Browser demo only: an in-browser stand-in for the SWNTQ backend's console API, with the same paths,
// shapes, roles and rules (two-person approval for live, secrets never shown, audit chain). Kept in
// localStorage under swntq.demo.console, so the demo page's "Start over" resets it.
import type {
  Verification,
  AuditEntry, Call, Change, ChangeKind, Env, FeeRule, FieldSpec, Health, ReconException, Report, Role, SecretState, StaffUser, Summary,
} from './types'

const KEY = 'swntq.demo.console'
export const DEMO_PASSWORD = 'Demo-Console-2026'
export const DEMO_CODE = '123456'
const HOUR = 3600_000

interface User { id: string; email: string; displayName: string; role: Role; active: boolean; mfa: boolean; password: string; mustChange: boolean; failed: number; lockedUntil: string | null; lastLoginAt: string | null; createdAt: string }
interface Secret { key: string; env: Env; name: string; fp: string; status: 'ACTIVE' | 'PREVIOUS' | 'RETIRED'; createdAt: string; by: string | null; retireAfter: string | null }
interface Integ { enabled: boolean; activeEnv: Env; settings: Record<Env, Record<string, string>> }
interface StoredChange extends Change { payload: Record<string, unknown> }
interface State {
  users: User[]; sessions: Record<string, { userId: string; expiresAt: string }>; tickets: Record<string, { userId: string; stage: string }>
  integ: Record<string, Integ>; secrets: Secret[]; changes: StoredChange[]; audit: (AuditEntry & { prev: string; hash: string })[]
  calls: Call[]; fees: FeeRule[]; reports: Report[]; exceptions: ReconException[]; balance: number; verifications: Verification[]
}

const F = (name: string, label: string, type: FieldSpec['type'], o: Partial<FieldSpec> = {}): FieldSpec => ({
  name, label, type, help: null, required: false, requiredInLive: false, default: null, choices: [], min: null, max: null, minLength: 0, rotationGraceHours: 0, ...o,
})

const INTEGRATIONS: { key: string; name: string; category: string; description: string; fields: FieldSpec[]; capabilities: Summary['capabilities']; docs: string; status: string | null }[] = [
  {
    key: 'egypt-post', name: 'Egypt Post', category: 'PAYMENT_RAIL',
    description: 'Cash top-ups at post offices, in-app debits from Egypt Post accounts, merchant payouts, T+1 settlement.',
    capabilities: ['CALL_LOG', 'INBOUND_SIGNED', 'FEES', 'SETTLEMENT', 'PREFUND'], docs: 'docs/egypt-post-api.md', status: null,
    fields: [
      F('baseUrl', 'API base URL', 'URL', { help: "Egypt Post's endpoint for this environment. Leave empty in sandbox to use SWNTQ's built-in mock.", requiredInLive: true }),
      F('healthPath', 'Health check path', 'TEXT', { help: 'Path called by the health check and connection test.', default: '/v1/health' }),
      F('timeoutMs', 'Timeout (ms)', 'NUMBER', { help: 'Longest wait for an answer. The contract asks Egypt Post to answer debits within 3 seconds.', required: true, default: '3000', min: 500, max: 30000 }),
      F('breakerFailureThreshold', 'Failures before pausing', 'NUMBER', { help: 'Consecutive failures that pause calls (circuit breaker), so a slow partner cannot stall the platform.', required: true, default: '5', min: 1, max: 100 }),
      F('breakerOpenSeconds', 'Pause length (seconds)', 'NUMBER', { help: 'How long calls stay paused before trying again.', required: true, default: '30', min: 5, max: 3600 }),
      F('outboundSigningKey', 'Signing key: SWNTQ to Egypt Post', 'SECRET', { help: 'HMAC key SWNTQ signs its requests with.', requiredInLive: true, minLength: 32 }),
      F('inboundSigningKey', 'Signing key: Egypt Post to SWNTQ', 'SECRET', { help: 'HMAC key Egypt Post signs cash top-up calls with. After a rotation the old key keeps working for 24 hours.', requiredInLive: true, minLength: 32, rotationGraceHours: 24 }),
    ],
  },
  {
    key: 'eta-ereceipt', name: 'ETA e-receipts', category: 'TAX',
    description: 'Sends each POS sale to the Egyptian Tax Authority as an e-receipt (B2C).',
    capabilities: [], docs: 'https://sdk.invoicing.eta.gov.eg/ereceiptapi/01-authenticate-pos/',
    status: 'Credentials and connection test only. Sending receipts is built with the e-receipt module.',
    fields: [
      F('identityUrl', 'Identity service URL', 'URL', { help: "ETA's token service.", required: true, default: 'https://id.preprod.eta.gov.eg' }),
      F('apiUrl', 'e-Receipt API URL', 'URL', { help: "ETA's e-receipt API.", required: true, default: 'https://api.preprod.invoicing.eta.gov.eg' }),
      F('taxpayerRin', 'Taxpayer registration number (RIN)', 'TEXT', { help: "SWNTQ's or the merchant's tax registration number.", requiredInLive: true }),
      F('posSerial', 'POS serial', 'TEXT', { help: 'Serial of the POS registered with ETA.', requiredInLive: true }),
      F('posOsVersion', 'POS OS version', 'TEXT', { default: 'Android' }),
      F('clientId', 'Client ID', 'TEXT', { help: "From ETA's portal when the POS is registered.", requiredInLive: true }),
      F('clientSecret', 'Client secret', 'SECRET', { requiredInLive: true, minLength: 8 }),
      F('preSharedKey', 'POS pre-shared key', 'SECRET', { requiredInLive: true, minLength: 4 }),
    ],
  },
]

// ---------------------------------------------------------------------------------------------- helpers

const now = () => new Date()
const iso = (d: Date | number) => new Date(d).toISOString()
const uid = () => crypto.randomUUID()
const fp = (s: string) => { let h = 0x811c9dc5; for (const c of s) { h ^= c.charCodeAt(0); h = Math.imul(h, 0x01000193) >>> 0 } return h.toString(16).padStart(8, '0') }
const userView = (u: User): StaffUser => ({ id: u.id, email: u.email, displayName: u.displayName, role: u.role, active: u.active, mfaEnrolled: u.mfa, lockedUntil: u.lockedUntil, lastLoginAt: u.lastLoginAt, createdAt: u.createdAt })
const rank: Record<Role, number> = { VIEWER: 0, OPERATOR: 1, ADMIN: 2 }

class Fail extends Error { constructor(public status: number, public code: string, message: string) { super(message) } }
const bad = (code: string, msg: string) => new Fail(400, code, msg)

let state: State
function load(): State {
  try { const s = localStorage.getItem(KEY); if (s) { const old = JSON.parse(s); if (Array.isArray(old.verifications)) return old } } catch { /* private mode */ }
  return seed()
}
function save() { try { localStorage.setItem(KEY, JSON.stringify(state)) } catch { /* ignore */ } }

function seed(): State {
  const t = Date.now()
  const user = (email: string, displayName: string, role: Role, days: number): User => ({
    id: uid(), email, displayName, role, active: true, mfa: true, password: DEMO_PASSWORD, mustChange: false, failed: 0, lockedUntil: null,
    lastLoginAt: iso(t - days * 86_400_000), createdAt: iso(t - 40 * 86_400_000),
  })
  const approved = { status: 'APPROVED' as const, proposedBy: null, decidedBy: null }
  const users = [user('amr@swntq.demo', 'Amr', 'ADMIN', 1), user('mona@swntq.demo', 'Mona', 'ADMIN', 2), user('karim@swntq.demo', 'Karim', 'OPERATOR', 1), user('salma@swntq.demo', 'Salma', 'VIEWER', 5)]
  const s: State = {
    users, sessions: {}, tickets: {}, secrets: [], changes: [], audit: [], calls: [], balance: 1_046_250_00, exceptions: [], reports: [], verifications: [],
    integ: {
      'egypt-post': { enabled: true, activeEnv: 'SANDBOX', settings: { SANDBOX: { healthPath: '/v1/health', timeoutMs: '3000', breakerFailureThreshold: '5', breakerOpenSeconds: '30' }, LIVE: { healthPath: '/v1/health', timeoutMs: '3000', breakerFailureThreshold: '5', breakerOpenSeconds: '30' } } },
      'eta-ereceipt': { enabled: false, activeEnv: 'SANDBOX', settings: { SANDBOX: { identityUrl: 'https://id.preprod.eta.gov.eg', apiUrl: 'https://api.preprod.invoicing.eta.gov.eg', posOsVersion: 'Android' }, LIVE: { identityUrl: 'https://id.eta.gov.eg', apiUrl: 'https://api.invoicing.eta.gov.eg', posOsVersion: 'Android' } } },
    },
    fees: [
      { id: uid(), code: 'EGYPT_POST_CASH_COLLECTION', rateBps: 7, fixedAmount: 100, minAmount: 600, maxAmount: null, taxBps: 0, effectiveFrom: '2024-02-10T22:00:00Z', note: 'Contract 11 Feb 2024: 0.07% + EGP 1, min EGP 6, taxes extra (tax rate to confirm)', ...approved },
      { id: uid(), code: 'EGYPT_POST_IN_APP_DEBIT', rateBps: 0, fixedAmount: 0, minAmount: null, maxAmount: null, taxBps: 0, effectiveFrom: '2026-02-10T22:00:00Z', note: 'Annex 2 sets no fee for in-app debits; update when agreed', ...approved },
      { id: uid(), code: 'MERCHANT_FEE', rateBps: 150, fixedAmount: 0, minAmount: null, maxAmount: null, taxBps: 0, effectiveFrom: '2024-02-10T22:00:00Z', note: 'SWNTQ merchant fee 1.5%, placeholder', ...approved },
      { id: uid(), code: 'MERCHANT_FEE', rateBps: 100, fixedAmount: 0, minAmount: null, maxAmount: null, taxBps: 0, effectiveFrom: '2026-11-30T22:00:00Z', note: 'SWNTQ merchant fee 1% (plan, Dec 2026). Editable', ...approved },
      { id: uid(), code: 'EGYPT_POST_FEE_SHARE', rateBps: 3000, fixedAmount: 0, minAmount: null, maxAmount: null, taxBps: 0, effectiveFrom: '2025-12-31T22:00:00Z', note: 'Egypt Post share of the SWNTQ merchant fee: 30% (SWNTQ keeps 70%). Editable', ...approved },
    ],
  }
  state = s
  s.secrets.push({ key: 'egypt-post', env: 'SANDBOX', name: 'inboundSigningKey', fp: fp('sandbox-inbound'), status: 'ACTIVE', createdAt: iso(t - 20 * 86_400_000), by: null, retireAfter: null })
  s.secrets.push({ key: 'egypt-post', env: 'SANDBOX', name: 'outboundSigningKey', fp: fp('sandbox-outbound'), status: 'ACTIVE', createdAt: iso(t - 20 * 86_400_000), by: 'amr@swntq.demo', retireAfter: null })

  // A day of sandbox traffic.
  const ops: [string, number, number | null][] = [['DEBIT_CUSTOMER', 40, 1], ['TRANSFER', 8, 1], ['LINK_ACCOUNT', 6, null], ['BALANCE_INQUIRY', 10, 1], ['SWNTQ_BALANCE', 12, null], ['SETTLEMENT_REPORT', 1, null], ['STATEMENT', 1, null]]
  let r = 7
  const rnd = () => (r = (r * 16807) % 2147483647) / 2147483647
  for (const [op, n, money] of ops) for (let i = 0; i < n; i++) {
    const at = t - rnd() * 23.5 * HOUR
    const roll = rnd()
    const status = op === 'DEBIT_CUSTOMER' && roll < 0.08 ? 'DECLINED' : roll > 0.975 ? 'UNAVAILABLE' : 'SUCCESS'
    s.calls.push(fakeCall(op, status, at, money ? Math.round(2000 + rnd() * 60000) : null, Math.round(40 + rnd() * 220)))
  }
  s.calls.sort((a, b) => b.at.localeCompare(a.at))

  // Settlement: the last five working days (Sunday to Thursday).
  const d = new Date(t); let made = 0
  while (made < 5) {
    d.setUTCDate(d.getUTCDate() - 1)
    const wd = d.getUTCDay(); if (wd === 5 || wd === 6) continue
    const cashCount = 120 + Math.round(rnd() * 90), cashAmount = cashCount * Math.round(25000 + rnd() * 30000)
    const cashFees = Math.round(cashCount * 600 + cashAmount * 0.0007)
    const value = new Date(d); do { value.setUTCDate(value.getUTCDate() + 1) } while (value.getUTCDay() === 5 || value.getUTCDay() === 6)
    s.reports.push({ businessDate: iso(d).slice(0, 10), cashCount, cashAmount, cashFees, debitCount: 300 + Math.round(rnd() * 200), debitAmount: Math.round(9_000_000 + rnd() * 6_000_000), debitFees: 0, expectedNetToBank: cashAmount - cashFees, expectedValueDate: iso(value).slice(0, 10), submitStatus: made === 0 ? 'READY' : 'SENT',
      refundCount: 3 + Math.round(rnd() * 5), refundAmount: Math.round(40_000 + rnd() * 90_000), reversalCount: Math.round(rnd() * 2), sha256: 'demo' + made, sentVia: made === 0 ? null : 'e-mail to the settlement desk' })
    const last = s.reports[s.reports.length - 1]; last.swntqFees = Math.round(last.debitAmount * 0.01); last.feeShare = Math.round(last.swntqFees * 0.3)
    made++
  }
  const day = (n: number) => iso(new Date(t - n * 86_400_000))
  s.verifications.push(
    { merchantId: uid(), merchantName: 'Pharmacy Nour', status: 'SUBMITTED', legalName: 'Nour Pharmacies LLC', commercialRegNo: '184522', taxRegNo: '512334901', ownerName: 'Nour El-Din Saleh', ownerNationalIdLast4: '2245', governorate: 'Monufia', address: '14 Gamal Abdel Nasser St, Shebin El Kom', submittedAt: day(1), reviewedAt: null, reviewNote: null, monthVolume: 1_245_000, monthlyCap: 2_000_000 },
    { merchantId: uid(), merchantName: 'Cafe Tahrir', status: 'SUBMITTED', legalName: 'Tahrir Coffee House', commercialRegNo: '90311', taxRegNo: '600122478', ownerName: 'Samir Fathy', ownerNationalIdLast4: '7781', governorate: 'Cairo', address: '3 Mohamed Mahmoud St, Downtown', submittedAt: day(0.3), reviewedAt: null, reviewNote: null, monthVolume: 382_500, monthlyCap: 2_000_000 },
    { merchantId: uid(), merchantName: 'Boutique Leila', status: 'APPROVED', legalName: 'Leila Fashion LLC', commercialRegNo: '123456', taxRegNo: '123456789', ownerName: 'Leila Hassan', ownerNationalIdLast4: '4567', governorate: 'Giza', address: '12 Tahrir St, Dokki', submittedAt: day(6), reviewedAt: day(5), reviewNote: 'CR extract and tax card checked', monthVolume: 6_830_000, monthlyCap: null },
  )
  const r0 = s.reports[1]
  s.exceptions.push({ id: uid(), businessDate: r0.businessDate, kind: 'AMOUNT_MISMATCH', detail: 'Cash collection EPC-58213: SWNTQ EGP 500.00, Egypt Post EGP 50.00', amountOurs: 50000, amountTheirs: 5000, disputedAmount: 45000, dueDate: s.reports[0].expectedValueDate, status: 'OPEN' })

  record(null, 'INTEGRATION_REGISTERED', 'integration:egypt-post', { enabled: true, env: 'SANDBOX' }, t - 40 * 86_400_000)
  record(null, 'INTEGRATION_REGISTERED', 'integration:eta-ereceipt', { enabled: false, env: 'SANDBOX' }, t - 40 * 86_400_000)
  record(users[0], 'CHANGE_PROPOSED', 'integration:egypt-post', { env: 'SANDBOX', kind: 'SECRET', summary: 'Set Signing key: SWNTQ to Egypt Post' }, t - 20 * 86_400_000)
  record(users[0], 'CHANGE_APPLIED', 'integration:egypt-post', { env: 'SANDBOX', kind: 'SECRET' }, t - 20 * 86_400_000)
  record(users[2], 'SETTLEMENT_REPORT_SENT', 'settlement:' + s.reports[0].businessDate, { status: 'SUBMITTED' }, t - 6 * HOUR)
  return s
}

function fakeCall(op: string, status: string, atRaw: number, amount: number | null, ms: number): Call {
  const at = Math.floor(atRaw)
  const ref = (p: string) => p + '-' + Math.floor(100000 + (at % 899999))
  const req: Record<string, unknown> = { idempotencyKey: uid() }
  let res: unknown = status === 'DECLINED' ? { code: 'insufficient_balance', reason: 'Not enough balance in the Egypt Post account' } : status === 'UNAVAILABLE' ? { reason: 'Egypt Post timed out' } : { value: 'ok' }
  let ext: string | null = null
  if (op === 'DEBIT_CUSTOMER') { Object.assign(req, { accountRef: 'EPA-1004' + (at % 97), amount, reference: 'PAY-' + (at % 100000), businessDate: iso(at).slice(0, 10) }); if (status === 'SUCCESS') { ext = ref('EPD'); res = { value: { debitRef: ext, amount } } } }
  if (op === 'TRANSFER') { Object.assign(req, { toAccountRef: 'EPA-2001' + (at % 89), amount, reference: 'PAYOUT-' + (at % 100000) }); if (status === 'SUCCESS') { ext = ref('EPX'); res = { value: { transferRef: ext, amount } } } }
  if (op === 'LINK_ACCOUNT') { Object.assign(req, { ownerId: uid(), nationalId: '***', phone: '•••• ' + (1000 + (at % 8999)), accountNumber: '•••• ' + (1000 + (at % 8999)) }); if (status === 'SUCCESS') { ext = 'EPA-' + (at % 100000); res = { value: { accountRef: ext, accountMasked: '****' + (1000 + (at % 8999)), mandateStatus: 'ACTIVE' } } } }
  if (op === 'BALANCE_INQUIRY') { Object.assign(req, { accountRef: 'EPA-1004' + (at % 97), amount }); if (status === 'SUCCESS') res = { value: true } }
  if (op === 'SWNTQ_BALANCE' && status === 'SUCCESS') res = { value: 104625000 }
  if (op === 'SETTLEMENT_REPORT') { Object.assign(req, { date: iso(at).slice(0, 10) }); ext = 'EPR-' + iso(at).slice(0, 10); res = { value: ext } }
  if (op === 'STATEMENT') { Object.assign(req, { date: iso(at).slice(0, 10) }); res = 'statement' }
  return { id: uid(), at: iso(at), operation: op, status, externalRef: ext, amount, durationMs: status === 'UNAVAILABLE' ? 3000 : ms, idempotencyKey: String(req.idempotencyKey), request: req, response: res }
}

function record(actor: User | null, action: string, target: string, detail: Record<string, unknown> = {}, at = Date.now()) {
  const prev = state.audit.length ? state.audit[state.audit.length - 1].hash : 'GENESIS'
  const e = { seq: state.audit.length + 1, at: iso(at), actorId: actor?.id ?? null, actorEmail: actor?.email ?? null, action, target, detail, ip: actor ? '10.20.0.15' : null }
  state.audit.push({ ...e, prev, hash: fp(prev + JSON.stringify(e)) })
}

// ---------------------------------------------------------------------------------------------- config rules

const info = (key: string) => INTEGRATIONS.find(i => i.key === key) ?? (() => { throw new Fail(404, 'not_found', 'Integration ' + key + ' not found') })()
const secretsOf = (key: string, env: Env, name: string) => state.secrets.filter(s => s.key === key && s.env === env && s.name === name)
const activeSecret = (key: string, env: Env, name: string) => secretsOf(key, env, name).find(s => s.status === 'ACTIVE')

function usesMock(key: string, env: Env) { return key === 'egypt-post' && env === 'SANDBOX' && !state.integ[key].settings.SANDBOX.baseUrl }

function health(key: string): Health {
  const g = state.integ[key]
  if (!g.enabled) return { level: 'OFF', detail: 'Switched off' }
  if (key === 'egypt-post') {
    if (usesMock(key, g.activeEnv)) return { level: 'UP', detail: 'Built-in mock (sandbox). No real money moves.' }
    if (!g.settings[g.activeEnv].baseUrl) return { level: 'NOT_CONFIGURED', detail: 'No API base URL for ' + g.activeEnv.toLowerCase() }
    return { level: 'UP', detail: 'HTTP 200 in 84 ms (simulated in this demo)' }
  }
  const s = g.settings[g.activeEnv]
  if (!s.clientId || !activeSecret(key, g.activeEnv, 'clientSecret')) return { level: 'NOT_CONFIGURED', detail: 'No ETA credentials yet' }
  return { level: 'UP', detail: 'Credentials set. Run a connection test to check them with ETA' }
}

function stats(key: string) {
  if (key !== 'egypt-post') return null
  const since = Date.now() - 24 * HOUR
  const c = state.calls.filter(x => Date.parse(x.at) > since)
  const ms = c.map(x => x.durationMs ?? 0).sort((a, b) => a - b)
  return { calls: c.length, success: c.filter(x => x.status === 'SUCCESS').length, declined: c.filter(x => x.status === 'DECLINED').length, unavailable: c.filter(x => x.status === 'UNAVAILABLE').length, p95Ms: ms.length ? ms[Math.min(ms.length - 1, Math.floor(ms.length * 0.95))] : null }
}

function expire() { for (const c of state.changes) if (c.status === 'PENDING' && Date.parse(c.expiresAt) < Date.now()) { c.status = 'EXPIRED'; c.decidedAt = iso(now()) } }

function summary(key: string): Summary {
  const i = info(key), g = state.integ[key]
  expire()
  return { key, name: i.name, category: i.category, description: i.description, enabled: g.enabled, activeEnv: g.activeEnv, health: health(key), capabilities: i.capabilities, status: i.status, stats24h: stats(key), pendingChanges: state.changes.filter(c => c.integrationKey === key && c.status === 'PENDING').length }
}

function envView(key: string, env: Env) {
  const i = info(key)
  const secrets: SecretState[] = i.fields.filter(f => f.type === 'SECRET').map(f => {
    const a = activeSecret(key, env, f.name)
    const p = secretsOf(key, env, f.name).find(s => s.status === 'PREVIOUS' && s.retireAfter && Date.parse(s.retireAfter) > Date.now())
    return { name: f.name, label: f.label, set: !!a, fingerprint: a?.fp ?? null, setAt: a?.createdAt ?? null, setBy: a ? a.by ?? 'start-up (Vault)' : null, previousFingerprint: p?.fp ?? null, previousValidUntil: p?.retireAfter ?? null }
  })
  return { env, settings: { ...state.integ[key].settings[env] }, secrets }
}

function validate(key: string, env: Env, changed: Record<string, string>): string[] {
  const i = info(key), errors: string[] = []
  for (const [k, v] of Object.entries(changed)) {
    const f = i.fields.find(x => x.name === k)
    if (!f || f.type === 'SECRET') { errors.push(k + ': unknown setting'); continue }
    if (v === '') { if (f.required || (env === 'LIVE' && f.requiredInLive)) errors.push(f.label + ': required'); continue }
    if (f.type === 'URL') {
      let u: URL | null = null; try { u = new URL(v) } catch { /* invalid */ }
      if (!u || !/^https?:$/.test(u.protocol)) errors.push(f.label + ': not a valid URL')
      else if (env === 'LIVE' && u.protocol !== 'https:') errors.push(f.label + ': live endpoints must use https')
      else if (u.username) errors.push(f.label + ': put credentials in a secret, not in the URL')
    }
    if (f.type === 'NUMBER') { const n = Number(v); if (!Number.isInteger(n)) errors.push(f.label + ': must be a whole number'); else if ((f.min != null && n < f.min) || (f.max != null && n > f.max)) errors.push(`${f.label}: between ${f.min} and ${f.max}`) }
  }
  return errors
}

function requireReady(key: string, env: Env) {
  const i = info(key), g = state.integ[key]
  const missing = i.fields.filter(f => f.required || (env === 'LIVE' && f.requiredInLive)).filter(f => f.type === 'SECRET' ? !activeSecret(key, env, f.name) : !g.settings[env][f.name])
  if (missing.length) throw bad('not_ready', (env === 'LIVE' ? 'Live' : 'Sandbox') + ' is missing: ' + missing.map(f => f.label).join(', '))
}

function propose(u: User, key: string, env: Env, kind: ChangeKind, summaryText: string, diff: Change['diff'], payload: Record<string, unknown>, reason: string | undefined, needsApproval: boolean) {
  if (needsApproval && !reason?.trim()) throw bad('reason_required', 'Say why, for the approver')
  expire()
  const clash = state.changes.some(c => c.integrationKey === key && c.status === 'PENDING' && c.kind === kind && (kind === 'ENABLE' || kind === 'ACTIVE_ENV' || c.env === env) && (c.payload.secretName ?? null) === (payload.secretName ?? null))
  if (clash) throw new Fail(409, 'change_pending', 'A change of this kind is already waiting for approval. Approve, reject or cancel it first')
  const c: StoredChange = { id: uid(), integrationKey: key, integrationName: info(key).name, env, kind, summary: summaryText, diff, reason: reason?.trim() || null, status: 'PENDING', proposedBy: u.email, proposedAt: iso(now()), expiresAt: iso(Date.now() + 24 * HOUR), decidedBy: null, decidedAt: null, decisionNote: null, payload }
  state.changes.unshift(c)
  record(u, 'CHANGE_PROPOSED', 'integration:' + key, { change: c.id, env, kind, summary: summaryText, reason: reason ?? null, needsApproval })
  if (!needsApproval) apply(u, c, true)
  return { status: c.status, change: strip(c) }
}

function apply(u: User, c: StoredChange, self: boolean, note?: string) {
  const g = state.integ[c.integrationKey]
  if (c.kind === 'SETTINGS') {
    const before = c.payload.before as Record<string, string | null>
    if (Object.entries(before).some(([k, v]) => (g.settings[c.env][k] ?? null) !== v)) throw new Fail(409, 'stale_change', 'These settings changed after this was proposed. Reject it and propose again')
    Object.assign(g.settings[c.env], c.payload.settings)
  }
  if (c.kind === 'SECRET') {
    const name = c.payload.name as string
    const grace = info(c.integrationKey).fields.find(f => f.name === name)?.rotationGraceHours ?? 0
    for (const s of secretsOf(c.integrationKey, c.env, name)) {
      if (s.status === 'PREVIOUS') s.status = 'RETIRED'
      else if (s.status === 'ACTIVE') { s.status = grace ? 'PREVIOUS' : 'RETIRED'; s.retireAfter = grace ? iso(Date.now() + grace * HOUR) : null }
    }
    state.secrets.push({ key: c.integrationKey, env: c.env, name, fp: c.payload.fingerprint as string, status: 'ACTIVE', createdAt: iso(now()), by: c.proposedBy, retireAfter: null })
  }
  if (c.kind === 'ENABLE') { if (c.payload.enabled) requireReady(c.integrationKey, g.activeEnv); g.enabled = c.payload.enabled as boolean }
  if (c.kind === 'ACTIVE_ENV') { requireReady(c.integrationKey, c.env); g.activeEnv = c.env }
  c.status = 'APPLIED'; c.decidedBy = u.email; c.decidedAt = iso(now()); c.decisionNote = note ?? null
  record(u, self ? 'CHANGE_APPLIED' : 'CHANGE_APPROVED', 'integration:' + c.integrationKey, { change: c.id, env: c.env, kind: c.kind, note: note ?? null })
}

const strip = (c: StoredChange): Change => { const { payload: _p, ...rest } = c; void _p; return rest }

// ---------------------------------------------------------------------------------------------- routes

type Ctx = { method: string; path: string; q: URLSearchParams; body: Record<string, unknown>; u: User | null }
type Handler = (c: Ctx, m: string[]) => unknown

function need(c: Ctx, min: Role): User {
  if (!c.u) throw new Fail(401, 'not_signed_in', 'Please sign in')
  if (rank[c.u.role] < rank[min]) throw new Fail(403, 'console_role', 'This needs the ' + min.toLowerCase() + ' role')
  return c.u
}

function startSession(u: User) {
  const token = 'demo.' + uid()
  const expiresAt = iso(Date.now() + 8 * HOUR)
  state.sessions[token] = { userId: u.id, expiresAt }
  u.failed = 0; u.lockedUntil = null; u.lastLoginAt = iso(now())
  record(u, 'SIGN_IN', 'console-user:' + u.email)
  return { accessToken: token, expiresIn: 900, me: { id: u.id, email: u.email, displayName: u.displayName, role: u.role, sessionExpiresAt: expiresAt } }
}

function failed(u: User, why: string) {
  u.failed++
  if (u.failed >= 5) { u.failed = 0; u.lockedUntil = iso(Date.now() + 15 * 60_000); record(null, 'ACCOUNT_LOCKED', 'console-user:' + u.email, { reason: why }) }
  else record(null, 'LOGIN_FAILED', 'console-user:' + u.email, { reason: why })
}

function ticketUser(t: unknown, stage: string) {
  const k = state.tickets[String(t)]
  if (!k || k.stage !== stage) throw new Fail(401, 'ticket_expired', 'Sign-in timed out. Start again')
  return state.users.find(x => x.id === k.userId)!
}

function checkPassword(pw: string, email: string) {
  if (pw.length < 12) throw bad('weak_password', 'Use at least 12 characters')
  if (pw.toLowerCase().includes(email.split('@')[0])) throw bad('weak_password', 'Do not use your email in the password')
}

const routes: [string, RegExp, Handler][] = [
  ['POST', /^\/v1\/console-auth\/login$/, c => {
    const email = String(c.body.email ?? '').trim().toLowerCase()
    const u = state.users.find(x => x.email === email && x.active)
    if (!u) { record(null, 'LOGIN_FAILED', 'console-user:' + email, { reason: 'unknown or disabled' }); throw new Fail(401, 'bad_credentials', 'Wrong email or password') }
    if (u.lockedUntil && Date.parse(u.lockedUntil) > Date.now()) throw new Fail(401, 'locked', 'Too many failed attempts. Try again after 15 minutes')
    if (c.body.password !== u.password) { failed(u, 'wrong password'); throw new Fail(401, 'bad_credentials', 'Wrong email or password') }
    const ticket = uid()
    if (!u.mfa) {
      state.tickets[ticket] = { userId: u.id, stage: 'enrol' }
      const secret = 'JBSWY3DPEHPK3PXPDEMO' + u.id.slice(0, 4).toUpperCase().replace(/[^A-Z2-7]/g, 'Q')
      return { ticket, next: 'ENROL', totpSecret: secret, totpUri: `otpauth://totp/SWNTQ%20Console:${encodeURIComponent(u.email)}?secret=${secret}&issuer=SWNTQ%20Console&digits=6&period=30`, mustChangePassword: u.mustChange }
    }
    state.tickets[ticket] = { userId: u.id, stage: 'mfa' }
    return { ticket, next: 'MFA', mustChangePassword: u.mustChange }
  }],
  ['POST', /^\/v1\/console-auth\/mfa$/, c => {
    const u = ticketUser(c.body.ticket, 'mfa')
    if (String(c.body.code).trim() !== DEMO_CODE) { failed(u, 'wrong authenticator code'); throw new Fail(401, 'bad_code', 'Wrong or already used code') }
    delete state.tickets[String(c.body.ticket)]
    return startSession(u)
  }],
  ['POST', /^\/v1\/console-auth\/enrol$/, c => {
    const u = ticketUser(c.body.ticket, 'enrol')
    if (String(c.body.code).trim() !== DEMO_CODE) { failed(u, 'wrong code at enrolment'); throw new Fail(401, 'bad_code', 'Wrong code. Check the time on your phone and try again') }
    if (u.mustChange) { const np = String(c.body.newPassword ?? ''); checkPassword(np, u.email); u.password = np; u.mustChange = false }
    u.mfa = true
    record(null, 'MFA_ENROLLED', 'console-user:' + u.email)
    delete state.tickets[String(c.body.ticket)]
    return startSession(u)
  }],
  ['POST', /^\/v1\/console-auth\/refresh$/, c => { const u = need(c, 'VIEWER'); return { accessToken: tokenOf(u), expiresIn: 900, me: meOf(u) } }],
  ['POST', /^\/v1\/console-auth\/sign-out$/, c => { const u = need(c, 'VIEWER'); for (const [t, s] of Object.entries(state.sessions)) if (s.userId === u.id) delete state.sessions[t]; record(u, 'SIGN_OUT', 'console-user:' + u.email); return null }],
  ['GET', /^\/v1\/console-auth\/me$/, c => meOf(need(c, 'VIEWER'))],
  ['POST', /^\/v1\/console-auth\/password$/, c => {
    const u = need(c, 'VIEWER')
    if (c.body.currentPassword !== u.password) throw new Fail(401, 'bad_credentials', 'Current password is wrong')
    checkPassword(String(c.body.newPassword ?? ''), u.email); u.password = String(c.body.newPassword); record(u, 'PASSWORD_CHANGED', 'console-user:' + u.email); return null
  }],

  ['GET', /^\/v1\/admin\/integrations$/, c => { need(c, 'VIEWER'); return INTEGRATIONS.map(i => summary(i.key)).sort((a, b) => a.name.localeCompare(b.name)) }],
  ['GET', /^\/v1\/admin\/integrations\/([\w-]+)$/, (c, m) => { need(c, 'VIEWER'); const i = info(m[1]); return { summary: summary(i.key), fields: i.fields, environments: (['SANDBOX', 'LIVE'] as Env[]).map(e => envView(i.key, e)), docs: i.docs } }],
  ['POST', /^\/v1\/admin\/integrations\/([\w-]+)\/test$/, (c, m) => {
    const u = need(c, 'OPERATOR'); const key = info(m[1]).key; const env = (c.q.get('env') ?? 'SANDBOX') as Env
    const s = state.integ[key].settings[env]
    let steps
    if (key === 'egypt-post' && usesMock(key, env)) {
      steps = [{ name: 'Reach the built-in mock', ok: true, detail: "Sandbox uses SWNTQ's mock of Egypt Post", ms: 3 }, { name: "Read SWNTQ's Egypt Post balance", ok: true, detail: 'EGP ' + (state.balance / 100).toLocaleString('en', { minimumFractionDigits: 2 }), ms: 54 }]
      state.calls.unshift(fakeCall('SWNTQ_BALANCE', 'SUCCESS', Date.now(), null, 54))
    } else if (key === 'egypt-post') {
      if (!s.baseUrl) steps = [{ name: 'Configuration', ok: false, detail: 'Set the API base URL first', ms: null }]
      else steps = [
        { name: 'Outbound signing key', ok: !!activeSecret(key, env, 'outboundSigningKey'), detail: activeSecret(key, env, 'outboundSigningKey') ? 'Set' : 'Not set: Egypt Post will refuse signed calls', ms: null },
        { name: 'Inbound signing key', ok: !!activeSecret(key, env, 'inboundSigningKey'), detail: activeSecret(key, env, 'inboundSigningKey') ? 'Set' : 'Not set: cash top-ups from post offices will be refused', ms: null },
        { name: 'Signed call to ' + s.baseUrl + (s.healthPath ?? ''), ok: true, detail: 'HTTP 200 in 84 ms (simulated in this demo)', ms: 84 },
      ]
    } else {
      steps = !s.clientId || !activeSecret(key, env, 'clientSecret')
        ? [{ name: 'Credentials', ok: false, detail: 'Set the client ID and client secret first', ms: null }]
        : [{ name: 'Get an access token from ETA', ok: false, detail: 'Not tried: this demo cannot reach ETA', ms: null }]
    }
    const ok = steps.every(x => x.ok)
    record(u, 'CONNECTION_TESTED', 'integration:' + key, { env, ok })
    return { ok, env, steps }
  }],
  ['GET', /^\/v1\/admin\/integrations\/([\w-]+)\/calls$/, (c, m) => {
    need(c, 'VIEWER'); if (m[1] !== 'egypt-post') return []
    const st = c.q.get('status'), op = c.q.get('operation'), before = c.q.get('before'), limit = Number(c.q.get('limit') ?? 50)
    return state.calls.filter(x => (!st || x.status === st) && (!op || x.operation === op) && (!before || x.at < before)).slice(0, limit)
  }],
  ['POST', /^\/v1\/admin\/integrations\/([\w-]+)\/settings\/(SANDBOX|LIVE)$/, (c, m) => {
    const u = need(c, 'ADMIN'); const key = info(m[1]).key; const env = m[2] as Env
    const cur = state.integ[key].settings[env]
    const changed: Record<string, string> = Object.fromEntries(Object.entries((c.body.settings ?? {}) as Record<string, string>).map(([k, v]) => [k, String(v).trim()]).filter(([k, v]) => (cur[k] ?? '') !== v))
    if (!Object.keys(changed).length) throw bad('no_change', 'Nothing changed')
    const errors = validate(key, env, changed)
    if (errors.length) throw bad('invalid_settings', errors.join('; '))
    const label = (n: string) => info(key).fields.find(f => f.name === n)?.label ?? n
    const diff = Object.entries(changed).map(([k, v]) => ({ field: k, label: label(k), before: cur[k] ?? null, after: v }))
    return propose(u, key, env, 'SETTINGS', 'Change ' + diff.map(d => d.label).join(', '), diff, { settings: changed, before: Object.fromEntries(Object.keys(changed).map(k => [k, cur[k] ?? null])) }, c.body.reason as string, env === 'LIVE')
  }],
  ['POST', /^\/v1\/admin\/integrations\/([\w-]+)\/secrets\/(SANDBOX|LIVE)\/(\w+)$/, (c, m) => {
    const u = need(c, 'ADMIN'); const key = info(m[1]).key; const env = m[2] as Env; const name = m[3]
    const f = info(key).fields.find(x => x.name === name && x.type === 'SECRET'); if (!f) throw new Fail(404, 'not_found', 'Secret not found')
    const v = String(c.body.value ?? '')
    if (!v || v !== v.trim()) throw bad('invalid_secret', f.label + ': remove spaces at the start or end')
    if (v.length < f.minLength) throw bad('invalid_secret', `${f.label}: at least ${f.minLength} characters`)
    const before = activeSecret(key, env, name)?.fp ?? null, after = fp(key + env + name + v)
    if (before === after) throw bad('no_change', 'This is already the current value')
    return propose(u, key, env, 'SECRET', (before ? 'Rotate ' : 'Set ') + f.label, [{ field: name, label: f.label, before: before && 'fingerprint ' + before, after: 'fingerprint ' + after }], { name, fingerprint: after, secretName: name }, c.body.reason as string, env === 'LIVE')
  }],
  ['POST', /^\/v1\/admin\/integrations\/([\w-]+)\/secrets\/(SANDBOX|LIVE)\/(\w+)\/retire-previous$/, (c, m) => {
    const u = need(c, 'ADMIN'); const prev = secretsOf(m[1], m[2] as Env, m[3]).filter(s => s.status === 'PREVIOUS')
    if (!prev.length) throw bad('no_previous', 'There is no previous value to retire')
    prev.forEach(s => (s.status = 'RETIRED')); record(u, 'SECRET_PREVIOUS_RETIRED', 'integration:' + m[1], { env: m[2], name: m[3] }); return null
  }],
  ['POST', /^\/v1\/admin\/integrations\/([\w-]+)\/enabled$/, (c, m) => {
    const u = need(c, 'ADMIN'); const key = info(m[1]).key; const g = state.integ[key]; const on = !!c.body.enabled
    if (g.enabled === on) throw bad('no_change', 'Already ' + (on ? 'on' : 'off'))
    if (on) requireReady(key, g.activeEnv)
    return propose(u, key, g.activeEnv, 'ENABLE', on ? 'Switch on' : 'Switch off', [{ field: 'enabled', label: 'Switched on', before: String(g.enabled), after: String(on) }], { enabled: on }, c.body.reason as string, on && g.activeEnv === 'LIVE')
  }],
  ['POST', /^\/v1\/admin\/integrations\/([\w-]+)\/active-env$/, (c, m) => {
    const u = need(c, 'ADMIN'); const key = info(m[1]).key; const g = state.integ[key]; const env = c.body.env as Env
    if (g.activeEnv === env) throw bad('no_change', 'Already using ' + env.toLowerCase())
    requireReady(key, env)
    return propose(u, key, env, 'ACTIVE_ENV', 'Use ' + env.toLowerCase(), [{ field: 'activeEnv', label: 'Environment in use', before: g.activeEnv, after: env }], { env }, c.body.reason as string, true)
  }],

  ['GET', /^\/v1\/admin\/changes$/, c => { need(c, 'VIEWER'); expire(); const st = c.q.get('status'); return state.changes.filter(x => !st || x.status === st).map(strip) }],
  ['POST', /^\/v1\/admin\/changes\/([\w-]+)\/(approve|reject|cancel)$/, (c, m) => {
    const u = m[2] === 'cancel' ? need(c, 'VIEWER') : need(c, 'ADMIN'); expire()
    const ch = state.changes.find(x => x.id === m[1]); if (!ch) throw new Fail(404, 'not_found', 'Change not found')
    if (ch.status !== 'PENDING') throw new Fail(409, 'not_pending', 'This change is already ' + ch.status.toLowerCase())
    const mine = ch.proposedBy === u.email, note = (c.body.note as string | undefined)?.trim() || undefined
    if (m[2] === 'approve') { if (mine) throw new Fail(403, 'four_eyes', 'A second admin must approve a change you proposed'); apply(u, ch, false, note) }
    else if (m[2] === 'reject') { if (mine) throw new Fail(403, 'own_change', 'Cancel your own change instead'); if (!note) throw bad('note_required', 'Say why it is rejected'); ch.status = 'REJECTED' }
    else { if (!mine) throw new Fail(403, 'not_yours', 'Only the person who proposed it can cancel it'); ch.status = 'CANCELLED' }
    if (m[2] !== 'approve') { ch.decidedBy = u.email; ch.decidedAt = iso(now()); ch.decisionNote = note ?? null; record(u, 'CHANGE_' + ch.status, 'integration:' + ch.integrationKey, { change: ch.id, note: note ?? null }) }
    return strip(ch)
  }],

  ['GET', /^\/v1\/admin\/audit$/, c => {
    need(c, 'VIEWER'); const t = c.q.get('target'), a = c.q.get('action')
    return state.audit.filter(e => (!t || e.target.startsWith(t)) && (!a || e.action === a)).slice().reverse().slice(0, Number(c.q.get('limit') ?? 100))
      .map(({ prev: _p, hash: _h, ...e }) => { void _p; void _h; return e })
  }],
  ['GET', /^\/v1\/admin\/audit\/verify$/, c => {
    need(c, 'VIEWER'); let prev = 'GENESIS'
    for (const e of state.audit) {
      const { prev: p, hash, ...rest } = e
      if (p !== prev) return { ok: false, checked: e.seq, brokenAt: e.seq, detail: `row ${e.seq} does not follow row before it (a row was removed or reordered)` }
      if (fp(prev + JSON.stringify(rest)) !== hash) return { ok: false, checked: e.seq, brokenAt: e.seq, detail: `row ${e.seq} was changed after it was written` }
      prev = hash
    }
    return { ok: true, checked: state.audit.length, brokenAt: null, detail: `All ${state.audit.length} entries intact` }
  }],

  ['GET', /^\/v1\/admin\/console-users$/, c => { need(c, 'VIEWER'); return state.users.map(userView).sort((a, b) => a.email.localeCompare(b.email)) }],
  ['POST', /^\/v1\/admin\/console-users$/, c => {
    const u = need(c, 'ADMIN'); const email = String(c.body.email ?? '').trim().toLowerCase()
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) throw bad('invalid_email', 'Enter a valid email')
    if (!String(c.body.displayName ?? '').trim()) throw bad('name_required', 'Enter a name')
    if (state.users.some(x => x.email === email)) throw new Fail(409, 'email_taken', 'A console user with this email exists')
    const temp = 'Temp-' + uid().slice(0, 13)
    const n: User = { id: uid(), email, displayName: String(c.body.displayName).trim(), role: c.body.role as Role, active: true, mfa: false, password: temp, mustChange: true, failed: 0, lockedUntil: null, lastLoginAt: null, createdAt: iso(now()) }
    state.users.push(n); record(u, 'USER_CREATED', 'console-user:' + email, { role: n.role })
    return { user: userView(n), temporaryPassword: temp }
  }],
  ['POST', /^\/v1\/admin\/console-users\/([\w-]+)\/(role|disable|enable|reset-mfa)$/, (c, m) => {
    const u = need(c, 'ADMIN'); const t = state.users.find(x => x.id === m[1]); if (!t) throw new Fail(404, 'not_found', 'Console user not found')
    if (t.id === u.id) throw bad('own_account', 'Ask another admin to change your own account')
    let out: unknown = null
    if (m[2] === 'role') { t.role = c.body.role as Role; record(u, 'USER_ROLE_CHANGED', 'console-user:' + t.email, { role: t.role }) }
    if (m[2] === 'disable' || m[2] === 'enable') { t.active = m[2] === 'enable'; t.lockedUntil = null; record(u, t.active ? 'USER_ENABLED' : 'USER_DISABLED', 'console-user:' + t.email) }
    if (m[2] === 'reset-mfa') { const temp = 'Temp-' + uid().slice(0, 13); t.mfa = false; t.password = temp; t.mustChange = true; record(u, 'USER_MFA_RESET', 'console-user:' + t.email); out = { temporaryPassword: temp } }
    for (const [k, s] of Object.entries(state.sessions)) if (s.userId === t.id) delete state.sessions[k]
    return out
  }],

  ['GET', /^\/v1\/admin\/fees$/, c => { need(c, 'VIEWER'); return state.fees.slice().sort((a, b) => a.code.localeCompare(b.code) || a.effectiveFrom.localeCompare(b.effectiveFrom)) }],
  ['POST', /^\/v1\/admin\/fees$/, c => {
    const u = need(c, 'ADMIN'); const b = c.body as unknown as FeeRule
    if (Date.parse(b.effectiveFrom) < Date.now()) throw bad('fee_in_past', 'A new price must start in the future, so past transactions keep their price')
    if (b.code === 'EGYPT_POST_FEE_SHARE' && Number(b.rateBps) > 10_000) throw bad('invalid_fee', "Egypt Post's share cannot be more than 100% of the SWNTQ fee")
    const r: FeeRule = { id: uid(), code: b.code, rateBps: Number(b.rateBps) || 0, fixedAmount: Number(b.fixedAmount) || 0, minAmount: b.minAmount ?? null, maxAmount: b.maxAmount ?? null, taxBps: Number(b.taxBps) || 0, effectiveFrom: iso(Date.parse(b.effectiveFrom)), note: b.note ?? null, status: 'PENDING', proposedBy: u.id, decidedBy: null }
    state.fees.push(r); record(u, 'FEE_RULE_PROPOSED', 'fee:' + r.code, { rule: r.id, rateBps: r.rateBps, fixed: r.fixedAmount, min: r.minAmount, from: r.effectiveFrom, note: r.note }); return r
  }],
  ['POST', /^\/v1\/admin\/fees\/([^/]+)\/(approve|reject)$/, (c, m) => {
    const u = need(c, 'ADMIN'); const r = state.fees.find(f => f.id === m[1])
    if (!r) throw new Fail(404, 'not_found', 'Fee rule not found')
    if (r.status !== 'PENDING') throw new Fail(409, 'fee_not_pending', 'This price was already decided')
    if (r.proposedBy === u.id) throw new Fail(403, 'four_eyes', 'Another admin must decide on a price you proposed')
    const approve = m[2] === 'approve'
    if (approve && Date.parse(r.effectiveFrom) < Date.now()) throw new Fail(409, 'fee_start_passed', 'The start date passed while waiting. Propose the price again with a new date')
    r.status = approve ? 'APPROVED' : 'REJECTED'; r.decidedBy = u.id
    record(u, approve ? 'FEE_RULE_APPROVED' : 'FEE_RULE_REJECTED', 'fee:' + r.code, { rule: r.id }); return r
  }],
  ['GET', /^\/v1\/admin\/settlement\/reports$/, c => { need(c, 'VIEWER'); return state.reports }],
  ['GET', /^\/v1\/admin\/settlement\/exceptions$/, c => { need(c, 'VIEWER'); return state.exceptions.filter(e => e.status === 'OPEN') }],
  ['POST', /^\/v1\/admin\/settlement\/exceptions\/([\w-]+)\/resolve$/, (c, m) => {
    const u = need(c, 'OPERATOR'); const e = state.exceptions.find(x => x.id === m[1]); if (!e) throw new Fail(404, 'not_found', 'Exception not found')
    e.status = String(c.body.status); record(u, 'SETTLEMENT_EXCEPTION_' + e.status, 'settlement-exception:' + e.id, { resolution: c.body.resolution }); return null
  }],
  ['GET', /^\/v1\/admin\/settlement\/report\.csv$/, c => {
    need(c, 'VIEWER'); const r = state.reports.find(x => x.businessDate === c.q.get('date')); if (!r) throw new Fail(404, 'not_found', 'Settlement report not found')
    return `record,reference,kind,amount_piastres,fee_piastres\nT,${r.businessDate},CASH_TOTAL,${r.cashAmount},${r.cashFees}\nT,${r.businessDate},IN_APP_DEBIT_TOTAL,${r.debitAmount},${r.debitFees}\nT,${r.expectedValueDate},EXPECTED_NET_TO_BANK,${r.expectedNetToBank},0\n`
  }],
  ['POST', /^\/v1\/admin\/settlement\/reports\/([\d-]+)\/sent$/, (c, m) => {
    const u = need(c, 'OPERATOR'); const r = state.reports.find(x => x.businessDate === m[1]); if (!r) throw new Fail(404, 'not_found', 'Settlement report not found')
    if (r.submitStatus !== 'READY' && r.submitStatus !== 'FAILED') throw new Fail(409, 'report_not_ready', 'This report is not waiting to be sent')
    r.submitStatus = 'SENT'; r.sentVia = String(c.body.via); record(u, 'SETTLEMENT_REPORT_SENT_BY_HAND', 'settlement:' + r.businessDate, { via: c.body.via }); return r
  }],
  ['GET', /^\/v1\/admin\/merchant-verifications$/, c => { need(c, 'VIEWER'); const st = c.q.get('status'); return state.verifications.filter(v => !st || v.status === st) }],
  ['POST', /^\/v1\/admin\/merchant-verifications\/([\w-]+)\/review$/, (c, m) => {
    const u = need(c, 'OPERATOR'); const v = state.verifications.find(x => x.merchantId === m[1]); if (!v) throw new Fail(404, 'not_found', 'Business not found')
    if (v.status !== 'SUBMITTED') throw new Fail(409, 'not_submitted', 'This business has nothing waiting for review')
    const decision = String(c.body.decision); if (decision === 'REJECTED' && !c.body.note) throw new Fail(400, 'note_required', 'Say what the business must fix')
    v.status = decision; v.reviewNote = (c.body.note as string) ?? null; v.reviewedAt = iso(now()); if (decision === 'APPROVED') v.monthlyCap = null
    record(u, 'MERCHANT_VERIFICATION_' + decision, 'merchant:' + v.merchantId, { note: c.body.note }); return v
  }],
  ['GET', /^\/v1\/admin\/treasury\/prefund$/, c => {
    need(c, 'VIEWER'); const required = 98_400_000
    const level = state.balance < required ? 'CRITICAL' : state.balance < required * 1.2 ? 'WARNING' : 'OK'
    return { balance: state.balance, required, busiestDayDebits: 98_400_000, busiestDayPayouts: 91_250_000, level, detail: level === 'OK' ? 'Egypt Post account covers one day of debits' : 'Egypt Post account close to the minimum' }
  }],
  ['POST', /^\/v1\/admin\/treasury\/prefund$/, c => {
    const u = need(c, 'OPERATOR'); state.balance += Number(c.body.amount) || 0
    record(u, 'PREFUND_RECORDED', 'treasury', { amount: c.body.amount, bankReference: c.body.bankReference }); return null
  }],
]

function tokenOf(u: User) { return Object.entries(state.sessions).find(([, s]) => s.userId === u.id)?.[0] ?? '' }
function meOf(u: User) { const s = state.sessions[tokenOf(u)]; return { id: u.id, email: u.email, displayName: u.displayName, role: u.role, sessionExpiresAt: s?.expiresAt ?? iso(now()) } }

/** Answers a console API request in the browser, like fetch() would from the real backend. */
export async function demoFetch(url: string, init: RequestInit): Promise<Response> {
  state ??= load()
  await new Promise(r => setTimeout(r, 120))
  const u = new URL(url, 'http://demo')
  const auth = (init.headers as Record<string, string>)?.Authorization?.replace('Bearer ', '')
  const session = auth ? state.sessions[auth] : undefined
  const user = session && Date.parse(session.expiresAt) > Date.now() ? state.users.find(x => x.id === session.userId && x.active) ?? null : null
  const ctx: Ctx = { method: init.method ?? 'GET', path: u.pathname, q: u.searchParams, body: init.body ? JSON.parse(String(init.body)) : {}, u: user }
  const json = (status: number, b: unknown) => new Response(b === null ? '' : typeof b === 'string' ? b : JSON.stringify(b), { status, headers: { 'Content-Type': typeof b === 'string' ? 'text/csv' : 'application/json' } })
  if (auth && !user && !u.pathname.endsWith('/login')) return json(401, { error: { code: 'session_ended', message: 'Your session ended. Please sign in again' } })
  for (const [m, re, h] of routes) {
    const match = u.pathname.match(re)
    if (m === ctx.method && match) {
      try { const out = h(ctx, [...match]); save(); return json(200, out ?? null) }
      catch (e) { save(); if (e instanceof Fail) return json(e.status, { error: { code: e.code, message: e.message } }); throw e }
    }
  }
  return json(404, { error: { code: 'not_found', message: 'No such endpoint in the demo: ' + u.pathname } })
}

/** For the sign-in screen's demo panel. */
export const demoAccounts = () => { state ??= load(); return state.users.filter(u => u.active).map(u => ({ email: u.email, name: u.displayName, role: u.role, enrolled: u.mfa })) }
