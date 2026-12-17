import fc from 'fast-check';
import { describe, expect, it } from 'vitest';
import { reconcile, type ExpectedMovement, type StatementMovement } from './reconcile.js';

const e = (
  trxId: string,
  amount: number,
  direction: 'credit' | 'debit' = 'credit',
  postRef: string | null = null,
): ExpectedMovement => ({ trxId, amount, direction, postRef });
const s = (
  trxId: string | null,
  amount: number,
  direction: 'credit' | 'debit' = 'credit',
  refNum = `R-${trxId}`,
): StatementMovement => ({ trxId, amount, direction, refNum });

describe('reconcile', () => {
  it('matches identical days and is balanced', () => {
    const r = reconcile(
      [e('a', 100), e('b', 200), e('p', 50, 'debit')],
      [s('a', 100), s('p', 50, 'debit'), s('b', 200)],
    );
    expect(r.summary).toMatchObject({
      matched: 3,
      missingAtPost: 0,
      missingAtSwntq: 0,
      amountMismatch: 0,
      balanced: true,
      swntqNet: 250,
      postNet: 250,
    });
  });
  it('flags a payment Swntq recorded but Post did not', () => {
    const r = reconcile([e('a', 100), e('b', 200)], [s('a', 100)]);
    expect(r.items.find((i) => i.trxId === 'b')?.result).toBe('missing_at_post');
    expect(r.summary.balanced).toBe(false);
  });
  it('flags a Post debit Swntq never recorded (usually a timeout)', () => {
    const r = reconcile([e('a', 100)], [s('a', 100), s('x', 75)]);
    expect(r.items.find((i) => i.trxId === 'x')?.result).toBe('missing_at_swntq');
  });
  it('flags amount mismatches', () => {
    const r = reconcile([e('a', 100)], [s('a', 101)]);
    expect(r.items[0]).toMatchObject({
      result: 'amount_mismatch',
      swntqAmount: 100,
      postAmount: 101,
    });
  });
  it('a payment and its reversal on the same day are two separate matches', () => {
    const r = reconcile(
      [e('a', 100), e('a', 100, 'debit')],
      [s('a', 100), s('a', 100, 'debit', 'REV')],
    );
    expect(r.summary.matched).toBe(2);
    expect(r.summary.balanced).toBe(true);
  });
  it('falls back to RefNum when Post omits the TrxId', () => {
    const r = reconcile([e('a', 100, 'credit', 'REF9')], [s(null, 100, 'credit', 'REF9')]);
    expect(r.summary.matched).toBe(1);
  });
  it('every input line is accounted for exactly once', () => {
    fc.assert(
      fc.property(
        fc.array(
          fc.record({
            id: fc.constantFrom('a', 'b', 'c', 'd'),
            amount: fc.integer({ min: 1, max: 1000 }),
            d: fc.constantFrom<'credit' | 'debit'>('credit', 'debit'),
          }),
          { maxLength: 10 },
        ),
        fc.array(
          fc.record({
            id: fc.constantFrom('a', 'b', 'c', 'e'),
            amount: fc.integer({ min: 1, max: 1000 }),
            d: fc.constantFrom<'credit' | 'debit'>('credit', 'debit'),
          }),
          { maxLength: 10 },
        ),
        (ex, st) => {
          const r = reconcile(
            ex.map((x) => e(x.id, x.amount, x.d)),
            st.map((x) => s(x.id, x.amount, x.d)),
          );
          const usedSwntq = r.items.filter((i) => i.swntqAmount !== null).length;
          const usedPost = r.items.filter((i) => i.postAmount !== null).length;
          expect(usedSwntq).toBe(ex.length);
          expect(usedPost).toBe(st.length);
          if (r.summary.balanced) expect(r.summary.swntqNet).toBe(r.summary.postNet);
        },
      ),
    );
  });
});
