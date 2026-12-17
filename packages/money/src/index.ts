/**
 * Money is always held as a whole number of piastres (1 EGP = 100 piastres).
 * Floating point never touches an amount: parsing, rates and rounding work on
 * integers (BigInt for intermediate products so large amounts cannot overflow).
 */

export type Piastres = number;

export const CURRENCY = 'EGP' as const;
export type Currency = typeof CURRENCY;

/** Largest amount accepted anywhere: EGP 10 billion. Keeps every product of
 * amount x rate far inside BigInt and every result inside Number.MAX_SAFE_INTEGER. */
export const MAX_PIASTRES = 1_000_000_000_000;

/** 1 basis point = 0.01%. 100% = 10,000 bp. Rates are integers in basis points. */
export type BasisPoints = number;
export const BP_PER_UNIT = 10_000;

export class MoneyError extends Error {
  override name = 'MoneyError';
}

export function assertPiastres(value: number, label = 'amount'): asserts value is Piastres {
  if (!Number.isSafeInteger(value)) {
    throw new MoneyError(`${label} must be a whole number of piastres, got ${value}`);
  }
  if (Math.abs(value) > MAX_PIASTRES) {
    throw new MoneyError(`${label} exceeds the maximum of ${MAX_PIASTRES} piastres`);
  }
}

export function assertPositive(value: number, label = 'amount'): asserts value is Piastres {
  assertPiastres(value, label);
  if (value <= 0) throw new MoneyError(`${label} must be greater than zero`);
}

export function assertBasisPoints(value: number, label = 'rate'): asserts value is BasisPoints {
  if (!Number.isSafeInteger(value) || value < 0 || value > BP_PER_UNIT) {
    throw new MoneyError(`${label} must be a whole number of basis points between 0 and 10000`);
  }
}

/** Divide two integers and round half away from zero (half up for positives). */
function divRoundHalfUp(numerator: bigint, denominator: bigint): bigint {
  if (denominator <= 0n) throw new MoneyError('denominator must be positive');
  const negative = numerator < 0n;
  const abs = negative ? -numerator : numerator;
  const q = (abs * 2n + denominator) / (denominator * 2n);
  return negative ? -q : q;
}

/** amount x rate, rounded half up to the piastre. */
export function percentOf(amount: Piastres, rate: BasisPoints): Piastres {
  assertPiastres(amount);
  assertBasisPoints(rate);
  return Number(divRoundHalfUp(BigInt(amount) * BigInt(rate), BigInt(BP_PER_UNIT)));
}

/** amount x share, where share is a fraction in basis points (same rounding). */
export const shareOf = percentOf;

export function clamp(value: Piastres, min?: Piastres | null, max?: Piastres | null): Piastres {
  let v = value;
  if (min != null && v < min) v = min;
  if (max != null && v > max) v = max;
  return v;
}

const AMOUNT_RE = /^(\d{1,11})(?:\.(\d{1,2}))?$/;

/** Parse a decimal EGP string ("500", "500.5", "500.50") into piastres. Rejects
 * anything with more than two decimals, signs, exponents or separators. */
export function parseEgp(text: string): Piastres {
  const m = AMOUNT_RE.exec(text.trim());
  if (!m) throw new MoneyError(`not a valid EGP amount: "${text}"`);
  const pounds = Number(m[1]);
  const frac = (m[2] ?? '').padEnd(2, '0');
  const value = pounds * 100 + Number(frac);
  assertPiastres(value);
  return value;
}

/** Format piastres as a plain decimal string with two places ("494.30"). */
export function toDecimalString(amount: Piastres): string {
  assertPiastres(amount);
  const negative = amount < 0;
  const abs = Math.abs(amount);
  const pounds = Math.trunc(abs / 100);
  const pt = abs % 100;
  return `${negative ? '-' : ''}${pounds}.${pt.toString().padStart(2, '0')}`;
}

/** Human formatting for receipts and screens. */
export function formatEgp(amount: Piastres, locale: 'en' | 'ar' = 'en'): string {
  return new Intl.NumberFormat(locale === 'ar' ? 'ar-EG' : 'en-EG', {
    style: 'currency',
    currency: CURRENCY,
    minimumFractionDigits: 2,
  }).format(amount / 100);
}

export function sum(values: readonly Piastres[]): Piastres {
  let total = 0;
  for (const v of values) {
    assertPiastres(v);
    total += v;
  }
  assertPiastres(total, 'sum');
  return total;
}
