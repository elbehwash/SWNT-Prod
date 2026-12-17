import { randomBytes } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { loadConfig, parseAdminKeys } from './config.js';
import { FieldCrypto, hashSecret, normalizeEgyptianMobile, verifySecret } from './crypto.js';

const key = () => randomBytes(32).toString('base64');

describe('field encryption', () => {
  const c = new FieldCrypto(key(), key());
  it('round-trips and never repeats a ciphertext', () => {
    const a = c.encrypt('29001011234567');
    expect(a).toMatch(/^v1\./);
    expect(a).not.toContain('29001011234567');
    expect(c.encrypt('29001011234567')).not.toBe(a);
    expect(c.decrypt(a)).toBe('29001011234567');
  });
  it('detects tampering', () => {
    const a = c.encrypt('secret');
    const parts = a.split('.');
    parts[3] = Buffer.from('tampered').toString('base64url');
    expect(() => c.decrypt(parts.join('.'))).toThrow();
  });
  it('lookup hashes are stable, keyed and separated by kind', () => {
    expect(c.lookupHash('phone', '01012345678')).toBe(c.lookupHash('phone', '01012345678'));
    expect(c.lookupHash('phone', 'x')).not.toBe(c.lookupHash('nid', 'x'));
    expect(new FieldCrypto(key(), key()).lookupHash('phone', 'x')).not.toBe(
      c.lookupHash('phone', 'x'),
    );
  });
  it('refuses short keys', () => {
    expect(() => new FieldCrypto(randomBytes(16).toString('base64'), key())).toThrow();
  });
});

describe('secrets and phones', () => {
  it('hashes PINs with a salt and verifies them', async () => {
    const h = await hashSecret('482915');
    expect(h).not.toBe(await hashSecret('482915'));
    expect(await verifySecret('482915', h)).toBe(true);
    expect(await verifySecret('482916', h)).toBe(false);
  });
  it.each([
    ['01012345678', '01012345678'],
    ['+201012345678', '01012345678'],
    ['00201112345678', '01112345678'],
    ['012 1234 5678', '01212345678'],
    ['01512345678', '01512345678'],
    ['01312345678', null],
    ['0101234567', null],
  ])('normalizes %s', (input, out) => expect(normalizeEgyptianMobile(input)).toBe(out));
});

describe('config', () => {
  const base = {
    DATABASE_URL: 'postgres://x',
    POST_ADAPTER_URL: 'http://adapter:8080',
    DATA_KEY: key(),
    HASH_KEY: key(),
    JWT_SECRET: 'x'.repeat(32),
  };
  it('applies safe defaults', () => {
    const c = loadConfig(base);
    expect(c.UNKNOWN_REVERSE_FALLBACK).toBe(false);
    expect(c.OTP_DEV_ECHO).toBe(false);
    expect(c.POST_TRNS_CODE).toBe('C');
  });
  it('refuses the OTP echo in production', () => {
    expect(() => loadConfig({ ...base, NODE_ENV: 'production', OTP_DEV_ECHO: 'true' })).toThrow(
      /OTP_DEV_ECHO/,
    );
  });
  it('reports missing settings by name', () => {
    expect(() => loadConfig({})).toThrow(/DATABASE_URL/);
  });
  it('parses admin keys', () => {
    expect([...parseAdminKeys('alice:k1, bob:k2')]).toEqual([
      ['k1', 'alice'],
      ['k2', 'bob'],
    ]);
    expect(() => parseAdminKeys('nokey')).toThrow();
  });
});
