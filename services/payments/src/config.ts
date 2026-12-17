import { z } from 'zod';

const bool = z.enum(['true', 'false', '1', '0']).transform((v) => v === 'true' || v === '1');

const schema = z.object({
  NODE_ENV: z.string().default('development'),
  PORT: z.coerce.number().int().default(8080),
  DATABASE_URL: z.string().min(1),
  DB_POOL_MAX: z.coerce.number().int().positive().default(20),
  /** Base URL of the post-adapter service. */
  POST_ADAPTER_URL: z.string().url(),
  POST_ADAPTER_TOKEN: z.string().optional(),
  /** 32-byte key, base64. Encrypts national IDs, phones and Post account numbers (AES-256-GCM).
   * Production: a data key unwrapped from the KMS/HSM at start-up. */
  DATA_KEY: z.string().min(1),
  /** Key for lookup hashes of phones and national IDs (HMAC-SHA256), base64. */
  HASH_KEY: z.string().min(1),
  /** Signs customer session tokens (HS256) and QR payloads. */
  JWT_SECRET: z.string().min(32),
  /** "name:key,name:key". Two different people are needed to approve a fee change. */
  ADMIN_KEYS: z.string().default(''),
  PUBLIC_PAY_URL: z.string().url().default('https://pay.swntq.com'),
  PAYMENT_TTL_SECONDS: z.coerce.number().int().positive().default(300),
  LINK_TTL_SECONDS: z.coerce
    .number()
    .int()
    .positive()
    .default(7 * 24 * 3600),
  /** Egypt Post TrnsCode / OperationCode for a customer payment (meaning to be confirmed with Post). */
  POST_TRNS_CODE: z.string().default('C'),
  POST_OPERATION_CODE: z.string().default('P'),
  /** Post keeps its fee at source from BenficaryFees (assumption to confirm). */
  POST_FEE_DEDUCTED_AT_SOURCE: bool.default(true),
  /** Resolve unknown payments by reversing them when Post has no status inquiry (needs Post's agreement). */
  UNKNOWN_REVERSE_FALLBACK: bool.default(false),
  /** Wait at least this long after a timeout before resolving (longer than Post's own processing timeout). */
  UNKNOWN_RESOLVE_AFTER_SECONDS: z.coerce.number().int().nonnegative().default(30),
  /** Background loop for unknown payments and expiry; 0 disables it (tests call it directly). */
  RESOLVER_INTERVAL_MS: z.coerce.number().int().nonnegative().default(5000),
  /** Return the OTP in the API response. Development and demos only, never production. */
  OTP_DEV_ECHO: bool.default(false),
  /** Starting limits (Phase 4), in piastres. */
  LIMIT_PER_PAYMENT: z.coerce.number().int().positive().default(2_000_000),
  LIMIT_PER_DAY: z.coerce.number().int().positive().default(3_000_000),
});

export type Config = z.infer<typeof schema>;

export function loadConfig(env: Record<string, string | undefined> = process.env): Config {
  const parsed = schema.safeParse(env);
  if (!parsed.success) {
    const issues = parsed.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; ');
    throw new Error(`invalid configuration: ${issues}`);
  }
  if (parsed.data.NODE_ENV === 'production' && parsed.data.OTP_DEV_ECHO) {
    throw new Error('OTP_DEV_ECHO must be false in production');
  }
  return parsed.data;
}

export function parseAdminKeys(spec: string): Map<string, string> {
  const map = new Map<string, string>(); // key -> name
  for (const pair of spec
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean)) {
    const i = pair.indexOf(':');
    if (i <= 0) throw new Error('ADMIN_KEYS must look like "name:key,name:key"');
    map.set(pair.slice(i + 1), pair.slice(0, i));
  }
  return map;
}
