// Shapes of the backend's console API (backend/src/main/kotlin/com/swntq/console and .../integrations).

export type Role = 'VIEWER' | 'OPERATOR' | 'ADMIN'
export type Env = 'SANDBOX' | 'LIVE'
export type HealthLevel = 'UP' | 'DEGRADED' | 'DOWN' | 'OFF' | 'NOT_CONFIGURED'
export type FieldType = 'TEXT' | 'URL' | 'NUMBER' | 'BOOLEAN' | 'CHOICE' | 'SECRET'
export type Capability = 'CALL_LOG' | 'INBOUND_SIGNED' | 'FEES' | 'SETTLEMENT' | 'PREFUND'
export type ChangeKind = 'SETTINGS' | 'SECRET' | 'ENABLE' | 'ACTIVE_ENV'
export type ChangeStatus = 'PENDING' | 'APPLIED' | 'REJECTED' | 'CANCELLED' | 'EXPIRED'

export interface Me { id: string; email: string; displayName: string; role: Role; sessionExpiresAt: string }
export interface Session { accessToken: string; expiresIn: number; me: Me }
export interface LoginStep { ticket: string; next: 'MFA' | 'ENROL'; totpSecret?: string; totpUri?: string; mustChangePassword: boolean }

export interface Health { level: HealthLevel; detail: string }
export interface CallStats { calls: number; success: number; declined: number; unavailable: number; p95Ms: number | null }
export interface Summary {
  key: string; name: string; category: string; description: string; enabled: boolean; activeEnv: Env; health: Health
  capabilities: Capability[]; status: string | null; stats24h: CallStats | null; pendingChanges: number
}
export interface FieldSpec {
  name: string; label: string; type: FieldType; help: string | null; required: boolean; requiredInLive: boolean
  default: string | null; choices: string[]; min: number | null; max: number | null; minLength: number; rotationGraceHours: number
}
export interface SecretState {
  name: string; label: string; set: boolean; fingerprint: string | null; setAt: string | null; setBy: string | null
  previousFingerprint: string | null; previousValidUntil: string | null
}
export interface EnvConfig { env: Env; settings: Record<string, string>; secrets: SecretState[] }
export interface Detail { summary: Summary; fields: FieldSpec[]; environments: EnvConfig[]; docs: string | null }
export interface TestStep { name: string; ok: boolean; detail: string; ms: number | null }
export interface TestResult { ok: boolean; env: Env; steps: TestStep[] }
export interface Call {
  id: string; at: string; operation: string; status: string; externalRef: string | null; amount: number | null
  durationMs: number | null; idempotencyKey: string; request: unknown; response: unknown
}
export interface DiffLine { field: string; label: string; before: string | null; after: string | null }
export interface Change {
  id: string; integrationKey: string; integrationName: string; env: Env; kind: ChangeKind; summary: string; diff: DiffLine[]
  reason: string | null; status: ChangeStatus; proposedBy: string; proposedAt: string; expiresAt: string
  decidedBy: string | null; decidedAt: string | null; decisionNote: string | null
}
export interface ChangeOutcome { status: ChangeStatus; change: Change }
export interface AuditEntry {
  seq: number; at: string; actorId: string | null; actorEmail: string | null; action: string; target: string
  detail: Record<string, unknown>; ip: string | null
}
export interface ChainCheck { ok: boolean; checked: number; brokenAt: number | null; detail: string }
export interface StaffUser {
  id: string; email: string; displayName: string; role: Role; active: boolean; mfaEnrolled: boolean
  lockedUntil: string | null; lastLoginAt: string | null; createdAt: string
}
export interface FeeRule {
  id: string; code: string; rateBps: number; fixedAmount: number; minAmount: number | null; maxAmount: number | null
  taxBps: number; effectiveFrom: string; note: string | null
  status: 'PENDING' | 'APPROVED' | 'REJECTED'; proposedBy: string | null; decidedBy: string | null
}
export interface Report {
  businessDate: string; cashCount: number; cashAmount: number; cashFees: number; debitCount: number; debitAmount: number
  debitFees: number; expectedNetToBank: number; expectedValueDate: string; submitStatus: string
  refundCount?: number; refundAmount?: number; reversalCount?: number; swntqFees?: number; feeShare?: number
  sha256?: string | null; sentVia?: string | null; sentNote?: string | null; submittedAt?: string | null
}
export interface ReconException {
  id: string; businessDate: string; kind: string; detail: string; amountOurs: number | null; amountTheirs: number | null
  disputedAmount: number | null; dueDate: string | null; status: string
}
export interface Prefund { balance: number | null; required: number; busiestDayDebits: number; busiestDayPayouts: number; level: string; detail: string }

export const roleRank: Record<Role, number> = { VIEWER: 0, OPERATOR: 1, ADMIN: 2 }
export const can = (me: Me | null, min: Role) => !!me && roleRank[me.role] >= roleRank[min]

export interface Verification {
  merchantId: string; merchantName: string | null; status: string; legalName: string | null; commercialRegNo: string | null
  taxRegNo: string | null; ownerName: string | null; ownerNationalIdLast4: string | null; governorate: string | null
  address: string | null; submittedAt: string | null; reviewedAt: string | null; reviewNote: string | null
  monthVolume: number; monthlyCap: number | null
}
