import { describe, expect, it } from 'vitest';
import {
  assertTransition,
  canTransition,
  isFinal,
  PAYMENT_STATUSES,
  type PaymentStatus,
} from './state.js';

describe('payment state machine', () => {
  it('follows the happy path', () => {
    const path: PaymentStatus[] = ['awaiting_payer', 'processing', 'succeeded', 'refunded'];
    for (let i = 1; i < path.length; i++) expect(canTransition(path[i - 1]!, path[i]!)).toBe(true);
  });
  it('an unknown payment can only be resolved, never re-processed', () => {
    expect(canTransition('unknown', 'processing')).toBe(false);
    expect(canTransition('unknown', 'succeeded')).toBe(true);
    expect(canTransition('unknown', 'failed')).toBe(true);
  });
  it('a payer cannot confirm twice', () => {
    expect(canTransition('processing', 'processing')).toBe(false);
    expect(canTransition('succeeded', 'processing')).toBe(false);
  });
  it('final states go nowhere', () => {
    for (const s of PAYMENT_STATUSES.filter(isFinal)) {
      for (const t of PAYMENT_STATUSES) expect(canTransition(s, t)).toBe(false);
    }
    expect(PAYMENT_STATUSES.filter(isFinal).sort()).toEqual([
      'cancelled',
      'declined',
      'expired',
      'failed',
      'refunded',
    ]);
  });
  it('a failed or expired payment is never charged later', () => {
    expect(() => assertTransition('failed', 'succeeded')).toThrow();
    expect(() => assertTransition('expired', 'processing')).toThrow();
  });
});
