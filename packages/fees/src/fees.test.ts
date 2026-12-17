import fc from 'fast-check';
import { describe, expect, it } from 'vitest';
import {
  computeFees,
  FeeError,
  postOwnRateFee,
  quote,
  selectRule,
  SUGGESTED_DEFAULT_RULE,
  validateRule,
  type FeeRule,
  type PaymentMethod,
} from './index.js';

const T0 = new Date('2027-01-01T00:00:00Z');

function rule(partial: Partial<FeeRule> = {}): FeeRule {
  return {
    id: 'r1',
    version: 1,
    name: 'test',
    scope: {},
    swntqFee: { rateBp: 100, fixed: 0 },
    swntqFeePayer: 'merchant',
    postFee: { model: 'none' },
    vatRateBp: 1400,
    validFrom: T0,
    ...partial,
  };
}

const EGP = (n: number) => Math.round(n * 100);

describe('Phase 4 worked examples (EGP 500 shop payment)', () => {
  it("today's Post price, merchant pays 1%: Swntq keeps -1.00", () => {
    const f = computeFees(
      rule({
        postFee: { model: 'own_rate', rateBp: 70, min: EGP(6), paidBy: 'swntq' },
      }),
      EGP(500),
    );
    expect(f.customerPays).toBe(EGP(500));
    expect(f.merchantReceives).toBe(EGP(494.3));
    expect(f.postFee).toBe(EGP(6));
    expect(f.swntqNet).toBe(EGP(-1));
    expect(f.vat).toBe(EGP(0.7));
  });

  it('option C, Post takes 30% of the Swntq fee (70/30 share)', () => {
    const f = computeFees(
      rule({ postFee: { model: 'share_of_swntq_fee', shareBp: 3000 } }),
      EGP(500),
    );
    expect(f.customerPays).toBe(EGP(500));
    expect(f.merchantReceives).toBe(EGP(494.3));
    expect(f.postFee).toBe(EGP(1.5));
    expect(f.swntqNet).toBe(EGP(3.5));
    expect(f.vat).toBe(EGP(0.7));
  });

  it('option D, 1.5% merchant fee, Post 0.7% with no minimum', () => {
    const f = computeFees(
      rule({
        swntqFee: { rateBp: 150, fixed: 0 },
        postFee: { model: 'own_rate', rateBp: 70, paidBy: 'swntq' },
      }),
      EGP(500),
    );
    expect(f.merchantReceives).toBe(EGP(491.45));
    expect(f.postFee).toBe(EGP(3.5));
    expect(f.swntqNet).toBe(EGP(4));
    expect(f.vat).toBe(EGP(1.05));
  });

  it('cash collection at a counter: customer pays Post 0.7% tiered per EGP 50,000', () => {
    const f = computeFees(
      rule({
        swntqFee: { rateBp: 0, fixed: 0 },
        postFee: {
          model: 'own_rate',
          rateBp: 70,
          min: EGP(6),
          tierSize: EGP(50_000),
          paidBy: 'customer',
        },
      }),
      EGP(60_000),
    );
    expect(f.customerPays).toBe(EGP(60_420));
    expect(f.merchantReceives).toBe(EGP(60_000));
    expect(f.postFee).toBe(EGP(420));
    expect(f.swntqNet).toBe(0);
  });
});

describe('suggested default rule', () => {
  const def = rule(SUGGESTED_DEFAULT_RULE);
  it('EGP 500: customer pays 506 (Post minimum), merchant gets 494.30', () => {
    const f = computeFees(def, EGP(500));
    expect(f.customerPays).toBe(EGP(506));
    expect(f.merchantReceives).toBe(EGP(494.3));
    expect(f.postFee).toBe(EGP(6));
    expect(f.postFeeFromCustomer).toBe(EGP(6));
    expect(f.swntqNet).toBe(EGP(5));
    expect(f.vat).toBe(EGP(0.7));
  });
  it('EGP 2,000: Post fee is 0.7% = 14.00, above the minimum', () => {
    expect(computeFees(def, EGP(2000)).postFee).toBe(EGP(14));
  });
  it('is a valid rule', () => expect(() => validateRule(def)).not.toThrow());
});

describe('Swntq fee components', () => {
  it('adds the fixed part and clamps to the minimum', () => {
    const f = computeFees(rule({ swntqFee: { rateBp: 100, fixed: 25, min: EGP(0.5) } }), EGP(10));
    // 1% of 10.00 = 0.10, + 0.25 = 0.35, clamped up to 0.50
    expect(f.swntqFeeGross).toBe(50);
  });
  it('clamps to the maximum', () => {
    const f = computeFees(
      rule({ swntqFee: { rateBp: 100, fixed: 0, max: EGP(50) } }),
      EGP(100_000),
    );
    expect(f.swntqFeeGross).toBe(EGP(50));
  });
  it('rounds half up to the piastre', () => {
    // 1% of 0.50 EGP = 0.5 piastre -> 1 piastre
    expect(computeFees(rule(), 50).swntqFeeGross).toBe(1);
    // 1% of 0.49 EGP = 0.49 piastre -> 0
    expect(computeFees(rule(), 49).swntqFeeGross).toBe(0);
  });
  it('customer-pays rule adds the fee and VAT on top', () => {
    const f = computeFees(rule({ swntqFeePayer: 'customer' }), EGP(500));
    expect(f.customerPays).toBe(EGP(505.7));
    expect(f.merchantReceives).toBe(EGP(500));
  });
  it('split rule shares the fee between customer and merchant', () => {
    const f = computeFees(rule({ swntqFeePayer: 'split', customerShareBp: 5000 }), EGP(500));
    expect(f.swntqFeeFromCustomer).toBe(EGP(2.5));
    expect(f.vatFromCustomer).toBe(EGP(0.35));
    expect(f.customerPays).toBe(EGP(502.85));
    expect(f.merchantReceives).toBe(EGP(497.15));
  });
  it('refuses a payment where fees exceed the amount', () => {
    expect(() => computeFees(rule({ swntqFee: { rateBp: 0, fixed: EGP(5) } }), EGP(1))).toThrow(
      FeeError,
    );
  });
  it('refuses zero, negative and fractional amounts', () => {
    for (const bad of [0, -100, 1.5, Number.NaN]) {
      expect(() => computeFees(rule(), bad)).toThrow(FeeError);
    }
  });
});

describe('Egypt Post own-rate tiers', () => {
  const spec = {
    model: 'own_rate' as const,
    rateBp: 70,
    min: EGP(6),
    tierSize: EGP(50_000),
    paidBy: 'customer' as const,
  };
  it('one tier below the minimum pays the minimum', () =>
    expect(postOwnRateFee(EGP(100), spec)).toBe(EGP(6)));
  it('exactly one tier', () => expect(postOwnRateFee(EGP(50_000), spec)).toBe(EGP(350)));
  it('a small remainder in a second tier pays that tier minimum', () =>
    expect(postOwnRateFee(EGP(50_001), spec)).toBe(EGP(356)));
  it('respects a maximum per tier', () =>
    expect(postOwnRateFee(EGP(120_000), { ...spec, max: EGP(300) })).toBe(EGP(300 + 300 + 140)));
});

describe('rule validation', () => {
  it.each<[string, Partial<FeeRule>]>([
    ['rate above 100%', { swntqFee: { rateBp: 10_001, fixed: 0 } }],
    ['negative fixed fee', { swntqFee: { rateBp: 0, fixed: -1 } }],
    ['fractional rate', { swntqFee: { rateBp: 1.5, fixed: 0 } }],
    ['min above max', { swntqFee: { rateBp: 0, fixed: 0, min: 10, max: 5 } }],
    ['split without share', { swntqFeePayer: 'split' }],
    ['empty validity window', { validTo: T0 }],
    [
      'zero tier size',
      { postFee: { model: 'own_rate', rateBp: 70, tierSize: 0, paidBy: 'swntq' } },
    ],
    ['band min above max', { minAmount: 100, maxAmount: 10 }],
  ])('rejects %s', (_label, patch) => {
    expect(() => validateRule(rule(patch))).toThrow(FeeError);
  });
});

describe('rule selection', () => {
  const base = rule({ id: 'default' });
  const category = rule({ id: 'pharmacy', scope: { merchantCategory: 'pharmacy' } });
  const merchant = rule({ id: 'm-42', scope: { merchantId: 'm42' } });
  const qrOnly = rule({ id: 'qr', scope: { method: 'qr' } });
  const ctx = (o: Partial<Parameters<typeof selectRule>[1]> = {}) => ({
    amount: EGP(100),
    method: 'link' as PaymentMethod,
    at: new Date('2027-02-01T00:00:00Z'),
    ...o,
  });

  it('falls back to the default rule', () => {
    expect(selectRule([base, category, merchant], ctx()).id).toBe('default');
  });
  it('category beats default, merchant beats category', () => {
    expect(selectRule([base, category], ctx({ merchantCategory: 'pharmacy' })).id).toBe('pharmacy');
    expect(
      selectRule(
        [base, category, merchant],
        ctx({ merchantCategory: 'pharmacy', merchantId: 'm42' }),
      ).id,
    ).toBe('m-42');
  });
  it('method-specific rule beats the default', () => {
    expect(selectRule([base, qrOnly], ctx({ method: 'qr' })).id).toBe('qr');
    expect(selectRule([base, qrOnly], ctx({ method: 'link' })).id).toBe('default');
  });
  it('respects validity dates: a new version takes over from its validFrom', () => {
    const v1 = rule({ id: 'd', version: 1, validTo: new Date('2027-03-01T00:00:00Z') });
    const v2 = rule({
      id: 'd',
      version: 2,
      validFrom: new Date('2027-03-01T00:00:00Z'),
      swntqFee: { rateBp: 120, fixed: 0 },
    });
    expect(selectRule([v1, v2], ctx({ at: new Date('2027-02-28T23:59:59Z') })).version).toBe(1);
    expect(selectRule([v1, v2], ctx({ at: new Date('2027-03-01T00:00:00Z') })).version).toBe(2);
  });
  it('respects amount bands', () => {
    const small = rule({ id: 'small', maxAmount: EGP(50), swntqFee: { rateBp: 0, fixed: 0 } });
    expect(selectRule([base, small], ctx({ amount: EGP(50) })).id).toBe('small');
    // equal specificity: latest validFrom then version decides; band excludes 'small' here
    expect(selectRule([base, small], ctx({ amount: EGP(50.01) })).id).toBe('default');
  });
  it('throws when nothing applies', () => {
    expect(() => selectRule([category], ctx())).toThrow(FeeError);
  });
  it('quote() selects and computes', () => {
    expect(quote([base], ctx({ amount: EGP(500) })).merchantReceives).toBe(EGP(494.3));
  });
});

// --- properties: these must hold for every valid rule and amount -----------------

const arbRule: fc.Arbitrary<FeeRule> = fc
  .record({
    rateBp: fc.integer({ min: 0, max: 500 }),
    fixed: fc.integer({ min: 0, max: 1000 }),
    min: fc.option(fc.integer({ min: 0, max: 1000 }), { nil: null }),
    maxExtra: fc.option(fc.integer({ min: 0, max: 100_000 }), { nil: null }),
    payer: fc.constantFrom<'merchant' | 'customer' | 'split'>('merchant', 'customer', 'split'),
    share: fc.integer({ min: 0, max: 10_000 }),
    vat: fc.integer({ min: 0, max: 2000 }),
    post: fc.oneof(
      fc.constant({ model: 'none' as const }),
      fc.record({
        model: fc.constant('share_of_swntq_fee' as const),
        shareBp: fc.integer({ min: 0, max: 10_000 }),
      }),
      fc.record({
        model: fc.constant('own_rate' as const),
        rateBp: fc.integer({ min: 0, max: 300 }),
        min: fc.option(fc.integer({ min: 0, max: 1000 }), { nil: null }),
        tierSize: fc.option(fc.integer({ min: 100, max: 10_000_000 }), { nil: null }),
        paidBy: fc.constantFrom<'customer' | 'swntq'>('customer', 'swntq'),
      }),
    ),
  })
  .map((r) =>
    rule({
      swntqFee: {
        rateBp: r.rateBp,
        fixed: r.fixed,
        min: r.min,
        max: r.maxExtra == null ? null : (r.min ?? 0) + r.maxExtra,
      },
      swntqFeePayer: r.payer,
      customerShareBp: r.share,
      vatRateBp: r.vat,
      postFee: r.post,
    }),
  );

const arbAmount = fc.integer({ min: 1, max: 1_000_000_000 }); // up to EGP 10 million

describe('fee invariants (property-based)', () => {
  it('money is conserved: customer pays = merchant + Post + Swntq net + VAT', () => {
    fc.assert(
      fc.property(arbRule, arbAmount, (r, amount) => {
        let f;
        try {
          f = computeFees(r, amount);
        } catch (e) {
          if (e instanceof FeeError && e.code === 'fees_exceed_amount') return true;
          throw e;
        }
        expect(f.customerPays).toBe(f.merchantReceives + f.postFee + f.swntqNet + f.vat);
        return true;
      }),
      { numRuns: 2000 },
    );
  });

  it('every figure is a whole number of piastres and none is negative (except Swntq net)', () => {
    fc.assert(
      fc.property(arbRule, arbAmount, (r, amount) => {
        try {
          const f = computeFees(r, amount);
          for (const [k, v] of Object.entries(f)) {
            if (typeof v !== 'number') continue;
            expect(Number.isSafeInteger(v), k).toBe(true);
            if (k !== 'swntqNet') expect(v, k).toBeGreaterThanOrEqual(0);
          }
        } catch (e) {
          if (!(e instanceof FeeError && e.code === 'fees_exceed_amount')) throw e;
        }
      }),
      { numRuns: 1000 },
    );
  });

  it('customer never pays less than the amount, merchant never receives more', () => {
    fc.assert(
      fc.property(arbRule, arbAmount, (r, amount) => {
        try {
          const f = computeFees(r, amount);
          expect(f.customerPays).toBeGreaterThanOrEqual(amount);
          expect(f.merchantReceives).toBeLessThanOrEqual(amount);
          expect(f.swntqFeeFromCustomer).toBeLessThanOrEqual(f.swntqFeeGross);
          expect(f.vatFromCustomer).toBeLessThanOrEqual(f.vat);
          expect(f.postFeeFromCustomer).toBeLessThanOrEqual(f.postFee);
        } catch (e) {
          if (!(e instanceof FeeError && e.code === 'fees_exceed_amount')) throw e;
        }
      }),
      { numRuns: 1000 },
    );
  });

  it('fees are monotonic in the amount for percentage-only rules', () => {
    fc.assert(
      fc.property(fc.integer({ min: 0, max: 500 }), arbAmount, arbAmount, (bp, a, b) => {
        const r = rule({ swntqFee: { rateBp: bp, fixed: 0 } });
        const [lo, hi] = a <= b ? [a, b] : [b, a];
        expect(computeFees(r, lo).swntqFeeGross).toBeLessThanOrEqual(
          computeFees(r, hi).swntqFeeGross,
        );
      }),
    );
  });

  it('is deterministic', () => {
    fc.assert(
      fc.property(arbRule, arbAmount, (r, amount) => {
        let a: unknown, b: unknown;
        try {
          a = computeFees(r, amount);
          b = computeFees(r, amount);
        } catch {
          return true;
        }
        expect(a).toEqual(b);
        return true;
      }),
      { numRuns: 300 },
    );
  });
});
