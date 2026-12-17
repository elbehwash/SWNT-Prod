/**
 * Fee engine. Fees are data: a FeeRule is a dated, versioned record that
 * finance staff edit (with a second person's approval) and every payment stores
 * the rule id and version it used, so past payments never change.
 *
 * Calculation order (Phase 4, "Fee engine and revenue share"):
 *   1. pick the most specific active rule (merchant > plan > category > method > default)
 *   2. Swntq fee = amount x rate + fixed, clamped to min and max
 *   3. Egypt Post fee = its own (tiered) rate, or a share of the Swntq fee
 *   4. VAT on the Swntq fee
 *   5. round every figure to the piastre, half up; each figure becomes its own ledger line
 */
import {
  assertBasisPoints,
  assertPiastres,
  assertPositive,
  clamp,
  percentOf,
  type BasisPoints,
  type Piastres,
} from '@swntq/money';

export const PAYMENT_METHODS = [
  'qr',
  'approval',
  'link',
  'otp',
  'nfc',
  'transfer',
  'cash_collection',
] as const;
export type PaymentMethod = (typeof PAYMENT_METHODS)[number];

/** Who pays the Swntq fee (and the VAT on it). */
export type FeePayer = 'merchant' | 'customer' | 'split';

export interface SwntqFeeSpec {
  rateBp: BasisPoints;
  fixed: Piastres;
  min?: Piastres | null;
  max?: Piastres | null;
}

export type PostFeeSpec =
  | { model: 'none' }
  /** Egypt Post's own price, e.g. 0.7% with a minimum of EGP 6, applied per tier of tierSize. */
  | {
      model: 'own_rate';
      rateBp: BasisPoints;
      min?: Piastres | null;
      max?: Piastres | null;
      tierSize?: Piastres | null;
      /** customer: added on top of what the customer pays. swntq: paid out of the Swntq fee. */
      paidBy: 'customer' | 'swntq';
    }
  /** Egypt Post receives a share of the Swntq fee (the 70/30 revenue share is shareBp = 3000). */
  | { model: 'share_of_swntq_fee'; shareBp: BasisPoints };

export interface FeeRuleScope {
  merchantId?: string | null;
  planId?: string | null;
  merchantCategory?: string | null;
  method?: PaymentMethod | null;
}

export interface FeeRule {
  id: string;
  version: number;
  name: string;
  scope: FeeRuleScope;
  /** Inclusive amount band the rule applies to. */
  minAmount?: Piastres | null;
  maxAmount?: Piastres | null;
  swntqFee: SwntqFeeSpec;
  swntqFeePayer: FeePayer;
  /** Part of the Swntq fee the customer pays when swntqFeePayer = 'split'. */
  customerShareBp?: BasisPoints | null;
  postFee: PostFeeSpec;
  vatRateBp: BasisPoints;
  validFrom: Date;
  validTo?: Date | null;
}

export interface FeeContext {
  amount: Piastres;
  method: PaymentMethod;
  merchantId?: string | null;
  planId?: string | null;
  merchantCategory?: string | null;
  at: Date;
}

export interface FeeBreakdown {
  ruleId: string;
  ruleVersion: number;
  amount: Piastres;
  /** Total debited from the customer's Egypt Post account. */
  customerPays: Piastres;
  /** Credited to the merchant (paid out in the daily payout). */
  merchantReceives: Piastres;
  /** Swntq fee before VAT and before Egypt Post's part. */
  swntqFeeGross: Piastres;
  /** Part of the gross Swntq fee charged to the customer (split or customer-pays rules). */
  swntqFeeFromCustomer: Piastres;
  vat: Piastres;
  vatFromCustomer: Piastres;
  postFee: Piastres;
  /** Part of Egypt Post's fee added on top of the customer's payment. */
  postFeeFromCustomer: Piastres;
  /** What Swntq keeps, before VAT. Can be negative when Post's minimum exceeds the Swntq fee. */
  swntqNet: Piastres;
}

export class FeeError extends Error {
  override name = 'FeeError';
  constructor(
    public readonly code: 'no_rule' | 'invalid_rule' | 'fees_exceed_amount' | 'invalid_amount',
    message: string,
  ) {
    super(message);
  }
}

export function validateRule(rule: FeeRule): void {
  const fail = (msg: string): never => {
    throw new FeeError('invalid_rule', `fee rule ${rule.id}: ${msg}`);
  };
  try {
    assertBasisPoints(rule.swntqFee.rateBp, 'swntqFee.rateBp');
    assertPiastres(rule.swntqFee.fixed, 'swntqFee.fixed');
    assertBasisPoints(rule.vatRateBp, 'vatRateBp');
    if (rule.swntqFee.fixed < 0) fail('fixed fee cannot be negative');
    for (const [k, v] of [
      ['swntqFee.min', rule.swntqFee.min],
      ['swntqFee.max', rule.swntqFee.max],
      ['minAmount', rule.minAmount],
      ['maxAmount', rule.maxAmount],
    ] as const) {
      if (v != null) {
        assertPiastres(v, k);
        if (v < 0) fail(`${k} cannot be negative`);
      }
    }
    if (
      rule.swntqFee.min != null &&
      rule.swntqFee.max != null &&
      rule.swntqFee.min > rule.swntqFee.max
    )
      fail('swntqFee.min is greater than swntqFee.max');
    if (rule.minAmount != null && rule.maxAmount != null && rule.minAmount > rule.maxAmount)
      fail('minAmount is greater than maxAmount');
    if (rule.swntqFeePayer === 'split') {
      if (rule.customerShareBp == null) fail('split rules need customerShareBp');
      assertBasisPoints(rule.customerShareBp!, 'customerShareBp');
    }
    const pf = rule.postFee;
    if (pf.model === 'own_rate') {
      assertBasisPoints(pf.rateBp, 'postFee.rateBp');
      if (pf.min != null) assertPiastres(pf.min, 'postFee.min');
      if (pf.max != null) assertPiastres(pf.max, 'postFee.max');
      if (pf.min != null && pf.max != null && pf.min > pf.max)
        fail('postFee.min is greater than postFee.max');
      if (pf.tierSize != null) assertPositive(pf.tierSize, 'postFee.tierSize');
    } else if (pf.model === 'share_of_swntq_fee') {
      assertBasisPoints(pf.shareBp, 'postFee.shareBp');
    }
    if (rule.validTo && rule.validTo <= rule.validFrom) fail('validTo must be after validFrom');
  } catch (e) {
    if (e instanceof FeeError) throw e;
    fail((e as Error).message);
  }
}

function specificity(rule: FeeRule): number {
  const s = rule.scope;
  return (
    (s.merchantId ? 16 : 0) +
    (s.planId ? 8 : 0) +
    (s.merchantCategory ? 4 : 0) +
    (s.method ? 2 : 0) +
    (rule.minAmount != null || rule.maxAmount != null ? 1 : 0)
  );
}

function matches(rule: FeeRule, ctx: FeeContext): boolean {
  const s = rule.scope;
  if (s.merchantId && s.merchantId !== ctx.merchantId) return false;
  if (s.planId && s.planId !== ctx.planId) return false;
  if (s.merchantCategory && s.merchantCategory !== ctx.merchantCategory) return false;
  if (s.method && s.method !== ctx.method) return false;
  if (rule.minAmount != null && ctx.amount < rule.minAmount) return false;
  if (rule.maxAmount != null && ctx.amount > rule.maxAmount) return false;
  if (ctx.at < rule.validFrom) return false;
  if (rule.validTo && ctx.at >= rule.validTo) return false;
  return true;
}

/** Most specific rule wins (merchant > plan > category > method > amount band); among equals, the latest validFrom, then the highest version. */
export function selectRule(rules: readonly FeeRule[], ctx: FeeContext): FeeRule {
  let best: FeeRule | undefined;
  for (const rule of rules) {
    if (!matches(rule, ctx)) continue;
    if (!best) {
      best = rule;
      continue;
    }
    const a = specificity(rule);
    const b = specificity(best);
    if (
      a > b ||
      (a === b && rule.validFrom > best.validFrom) ||
      (a === b &&
        rule.validFrom.getTime() === best.validFrom.getTime() &&
        rule.version > best.version)
    ) {
      best = rule;
    }
  }
  if (!best) {
    throw new FeeError(
      'no_rule',
      `no active fee rule for method ${ctx.method} and amount ${ctx.amount}`,
    );
  }
  return best;
}

/** Egypt Post's own price, applied per tier: each tierSize slice is charged
 * rate x slice clamped to [min, max] ("EGP 7 per 1,000, minimum EGP 6, tiered per EGP 50,000"). */
export function postOwnRateFee(
  amount: Piastres,
  spec: Extract<PostFeeSpec, { model: 'own_rate' }>,
): Piastres {
  const tier = spec.tierSize ?? null;
  if (tier == null || amount <= tier) {
    return clamp(percentOf(amount, spec.rateBp), spec.min, spec.max);
  }
  const fullTiers = Math.floor(amount / tier);
  const remainder = amount - fullTiers * tier;
  const perFullTier = clamp(percentOf(tier, spec.rateBp), spec.min, spec.max);
  const last = remainder > 0 ? clamp(percentOf(remainder, spec.rateBp), spec.min, spec.max) : 0;
  return fullTiers * perFullTier + last;
}

export function computeFees(rule: FeeRule, amount: Piastres): FeeBreakdown {
  try {
    assertPositive(amount);
  } catch (e) {
    throw new FeeError('invalid_amount', (e as Error).message);
  }
  validateRule(rule);

  const swntqFeeGross = clamp(
    percentOf(amount, rule.swntqFee.rateBp) + rule.swntqFee.fixed,
    rule.swntqFee.min,
    rule.swntqFee.max,
  );
  const vat = percentOf(swntqFeeGross, rule.vatRateBp);

  let swntqFeeFromCustomer: Piastres;
  let vatFromCustomer: Piastres;
  switch (rule.swntqFeePayer) {
    case 'merchant':
      swntqFeeFromCustomer = 0;
      vatFromCustomer = 0;
      break;
    case 'customer':
      swntqFeeFromCustomer = swntqFeeGross;
      vatFromCustomer = vat;
      break;
    case 'split':
      swntqFeeFromCustomer = percentOf(swntqFeeGross, rule.customerShareBp!);
      vatFromCustomer = percentOf(swntqFeeFromCustomer, rule.vatRateBp);
      // never let rounding move more VAT to the customer than exists
      if (vatFromCustomer > vat) vatFromCustomer = vat;
      break;
  }

  let postFee: Piastres = 0;
  let postFeeFromCustomer: Piastres = 0;
  const pf = rule.postFee;
  if (pf.model === 'own_rate') {
    postFee = postOwnRateFee(amount, pf);
    if (pf.paidBy === 'customer') postFeeFromCustomer = postFee;
  } else if (pf.model === 'share_of_swntq_fee') {
    postFee = percentOf(swntqFeeGross, pf.shareBp);
  }

  const customerPays = amount + swntqFeeFromCustomer + vatFromCustomer + postFeeFromCustomer;
  const merchantReceives =
    amount - (swntqFeeGross - swntqFeeFromCustomer) - (vat - vatFromCustomer);
  const swntqNet = swntqFeeGross - (postFee - postFeeFromCustomer);

  if (merchantReceives < 0) {
    throw new FeeError(
      'fees_exceed_amount',
      `fees (${amount - merchantReceives}) exceed the payment amount (${amount})`,
    );
  }
  assertPiastres(customerPays, 'customerPays');

  return {
    ruleId: rule.id,
    ruleVersion: rule.version,
    amount,
    customerPays,
    merchantReceives,
    swntqFeeGross,
    swntqFeeFromCustomer,
    vat,
    vatFromCustomer,
    postFee,
    postFeeFromCustomer,
    swntqNet,
  };
}

/** Select the rule for a payment and compute its fees in one step. */
export function quote(rules: readonly FeeRule[], ctx: FeeContext): FeeBreakdown {
  return computeFees(selectRule(rules, ctx), ctx.amount);
}

/**
 * Suggested starting rules (editable; seeded as data, not hard-coded at runtime):
 * - Swntq merchant fee 1% (suggested), paid by the merchant, VAT 14%.
 * - Egypt Post's current price: 0.7%, minimum EGP 6, tiered per EGP 50,000, paid by the customer.
 */
export const SUGGESTED_DEFAULT_RULE: Omit<FeeRule, 'id' | 'version' | 'validFrom'> = {
  name: 'Default: Swntq 1% (merchant) + Egypt Post 0.7% min EGP 6 (customer)',
  scope: {},
  swntqFee: { rateBp: 100, fixed: 0 },
  swntqFeePayer: 'merchant',
  postFee: { model: 'own_rate', rateBp: 70, min: 600, tierSize: 5_000_000, paidBy: 'customer' },
  vatRateBp: 1400,
};
