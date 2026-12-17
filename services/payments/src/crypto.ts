import {
  createCipheriv,
  createDecipheriv,
  createHash,
  createHmac,
  randomBytes,
  randomInt,
  scrypt as scryptCb,
  timingSafeEqual,
} from 'node:crypto';
import { promisify } from 'node:util';

const scrypt = promisify(scryptCb) as (pw: string, salt: Buffer, len: number) => Promise<Buffer>;

/** Field encryption (AES-256-GCM). Format: v1.<iv>.<tag>.<ciphertext>, base64url. */
export class FieldCrypto {
  private readonly dataKey: Buffer;
  private readonly hashKey: Buffer;

  constructor(dataKeyB64: string, hashKeyB64: string) {
    this.dataKey = Buffer.from(dataKeyB64, 'base64');
    this.hashKey = Buffer.from(hashKeyB64, 'base64');
    if (this.dataKey.length !== 32) throw new Error('DATA_KEY must be 32 bytes (base64)');
    if (this.hashKey.length < 32) throw new Error('HASH_KEY must be at least 32 bytes (base64)');
  }

  encrypt(plain: string): string {
    const iv = randomBytes(12);
    const c = createCipheriv('aes-256-gcm', this.dataKey, iv);
    const ct = Buffer.concat([c.update(plain, 'utf8'), c.final()]);
    return ['v1', iv, c.getAuthTag(), ct]
      .map((p) => (typeof p === 'string' ? p : p.toString('base64url')))
      .join('.');
  }

  decrypt(token: string): string {
    const [v, iv, tag, ct] = token.split('.');
    if (v !== 'v1' || !iv || !tag || ct === undefined) throw new Error('unsupported ciphertext');
    const d = createDecipheriv('aes-256-gcm', this.dataKey, Buffer.from(iv, 'base64url'));
    d.setAuthTag(Buffer.from(tag, 'base64url'));
    return Buffer.concat([d.update(Buffer.from(ct, 'base64url')), d.final()]).toString('utf8');
  }

  /** Keyed lookup hash, so equal values can be found without storing them in clear. */
  lookupHash(kind: string, value: string): string {
    return createHmac('sha256', this.hashKey).update(`${kind}:${value}`).digest('base64url');
  }
}

export const sha256 = (s: string) => createHash('sha256').update(s).digest('hex');

export function newApiKey(): { key: string; hash: string; prefix: string } {
  const key = `sk_live_${randomBytes(24).toString('base64url')}`;
  return { key, hash: sha256(key), prefix: key.slice(0, 12) };
}

export function newOtp(): string {
  return randomInt(0, 1_000_000).toString().padStart(6, '0');
}

export function randomToken(bytes = 16): string {
  return randomBytes(bytes).toString('base64url');
}

/** PIN hashing with scrypt and a random salt. */
export async function hashSecret(secret: string): Promise<string> {
  const salt = randomBytes(16);
  const dk = await scrypt(secret, salt, 32);
  return `scrypt.${salt.toString('base64url')}.${dk.toString('base64url')}`;
}

export async function verifySecret(secret: string, stored: string): Promise<boolean> {
  const [alg, salt, hash] = stored.split('.');
  if (alg !== 'scrypt' || !salt || !hash) return false;
  const dk = await scrypt(secret, Buffer.from(salt, 'base64url'), 32);
  const expected = Buffer.from(hash, 'base64url');
  return expected.length === dk.length && timingSafeEqual(expected, dk);
}

export function safeEqual(a: string, b: string): boolean {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

/** Egyptian mobile numbers: 01[0125]xxxxxxxx, also accepted with +20 / 0020. */
export function normalizeEgyptianMobile(input: string): string | null {
  const d = input.replace(/[\s-]/g, '');
  const m = /^(?:\+20|0020|20)?0?(1[0125]\d{8})$/.exec(d);
  return m ? `0${m[1]}` : null;
}

export function last4(s: string): string {
  return s.slice(-4);
}
