import fc from 'fast-check';
import { describe, expect, it } from 'vitest';
import {
  assertPiastres,
  clamp,
  MAX_PIASTRES,
  MoneyError,
  parseEgp,
  percentOf,
  sum,
  toDecimalString,
} from './index.js';

describe('parseEgp', () => {
  it.each([
    ['500', 50000],
    ['500.5', 50050],
    ['500.50', 50050],
    ['0.01', 1],
    [' 12.3 ', 1230],
  ])('%s -> %i piastres', (text, expected) => expect(parseEgp(text)).toBe(expected));

  it.each([
    '',
    '-1',
    '1.234',
    '1e3',
    '1,000',
    'abc',
    '.5',
    '5.',
    '+5',
    '12345678901',
    '123456789012',
  ])('rejects %j', (text) => expect(() => parseEgp(text)).toThrow(MoneyError));

  it('round-trips with toDecimalString', () => {
    fc.assert(
      fc.property(fc.integer({ min: 0, max: MAX_PIASTRES }), (p) => {
        expect(parseEgp(toDecimalString(p))).toBe(p);
      }),
    );
  });
});

describe('toDecimalString', () => {
  it('formats with two places', () => {
    expect(toDecimalString(49430)).toBe('494.30');
    expect(toDecimalString(5)).toBe('0.05');
    expect(toDecimalString(-100)).toBe('-1.00');
  });
});

describe('percentOf', () => {
  it('rounds half up', () => {
    expect(percentOf(50, 100)).toBe(1); // 0.5 -> 1
    expect(percentOf(49, 100)).toBe(0);
    expect(percentOf(150, 100)).toBe(2); // 1.5 -> 2
    expect(percentOf(-50, 100)).toBe(-1); // half away from zero
  });
  it('is exact for large amounts (no float error)', () => {
    expect(percentOf(MAX_PIASTRES, 70)).toBe(7_000_000_000);
    expect(percentOf(999_999_999_999, 1)).toBe(100_000_000);
  });
  it('never exceeds the amount and is never negative for positive inputs', () => {
    fc.assert(
      fc.property(
        fc.integer({ min: 0, max: MAX_PIASTRES }),
        fc.integer({ min: 0, max: 10_000 }),
        (a, bp) => {
          const v = percentOf(a, bp);
          expect(v).toBeGreaterThanOrEqual(0);
          expect(v).toBeLessThanOrEqual(a);
          // within half a piastre of the exact value
          expect(Math.abs(v * 10_000 - a * bp)).toBeLessThanOrEqual(5_000);
        },
      ),
    );
  });
  it('rejects invalid rates', () => {
    expect(() => percentOf(100, -1)).toThrow(MoneyError);
    expect(() => percentOf(100, 10_001)).toThrow(MoneyError);
    expect(() => percentOf(100, 0.5)).toThrow(MoneyError);
  });
});

describe('guards', () => {
  it('assertPiastres rejects fractions, NaN and huge values', () => {
    for (const v of [0.1, Number.NaN, Infinity, MAX_PIASTRES + 1]) {
      expect(() => assertPiastres(v)).toThrow(MoneyError);
    }
  });
  it('clamp and sum', () => {
    expect(clamp(5, 10, 20)).toBe(10);
    expect(clamp(25, 10, 20)).toBe(20);
    expect(clamp(15, null, null)).toBe(15);
    expect(sum([1, 2, 3])).toBe(6);
  });
});
