import type { Queryable } from '@swntq/db';
import { validateRule, type FeeRule, type PaymentMethod, type PostFeeSpec } from '@swntq/fees';

export interface FeeRuleRow {
  id: string;
  version: number;
  name: string;
  merchant_id: string | null;
  plan_id: string | null;
  merchant_category: string | null;
  method: PaymentMethod | null;
  min_amount: number | null;
  max_amount: number | null;
  swntq_rate_bp: number;
  swntq_fixed: number;
  swntq_min: number | null;
  swntq_max: number | null;
  swntq_payer: FeeRule['swntqFeePayer'];
  customer_share_bp: number | null;
  post_model: PostFeeSpec['model'];
  post_rate_bp: number | null;
  post_min: number | null;
  post_max: number | null;
  post_tier_size: number | null;
  post_paid_by: 'customer' | 'swntq' | null;
  post_share_bp: number | null;
  vat_rate_bp: number;
  valid_from: Date;
  valid_to: Date | null;
  status: string;
  created_by: string;
  approved_by: string | null;
}

export function rowToRule(r: FeeRuleRow): FeeRule {
  let postFee: PostFeeSpec;
  if (r.post_model === 'own_rate') {
    postFee = {
      model: 'own_rate',
      rateBp: r.post_rate_bp ?? 0,
      min: r.post_min,
      max: r.post_max,
      tierSize: r.post_tier_size,
      paidBy: r.post_paid_by ?? 'swntq',
    };
  } else if (r.post_model === 'share_of_swntq_fee') {
    postFee = { model: 'share_of_swntq_fee', shareBp: r.post_share_bp ?? 0 };
  } else {
    postFee = { model: 'none' };
  }
  return {
    id: r.id,
    version: r.version,
    name: r.name,
    scope: {
      merchantId: r.merchant_id,
      planId: r.plan_id,
      merchantCategory: r.merchant_category,
      method: r.method,
    },
    minAmount: r.min_amount,
    maxAmount: r.max_amount,
    swntqFee: { rateBp: r.swntq_rate_bp, fixed: r.swntq_fixed, min: r.swntq_min, max: r.swntq_max },
    swntqFeePayer: r.swntq_payer,
    customerShareBp: r.customer_share_bp,
    postFee,
    vatRateBp: r.vat_rate_bp,
    validFrom: r.valid_from,
    validTo: r.valid_to,
  };
}

/** Approved rules whose validity window is not over. */
export async function loadActiveRules(db: Queryable, at = new Date()): Promise<FeeRule[]> {
  const r = await db.query<FeeRuleRow>(
    `SELECT * FROM payments.fee_rules
      WHERE status = 'approved' AND (valid_to IS NULL OR valid_to > $1)`,
    [at],
  );
  return r.rows.map(rowToRule);
}

export function ruleToColumns(rule: FeeRule) {
  const pf = rule.postFee;
  validateRule(rule);
  return {
    name: rule.name,
    merchant_id: rule.scope.merchantId ?? null,
    plan_id: rule.scope.planId ?? null,
    merchant_category: rule.scope.merchantCategory ?? null,
    method: rule.scope.method ?? null,
    min_amount: rule.minAmount ?? null,
    max_amount: rule.maxAmount ?? null,
    swntq_rate_bp: rule.swntqFee.rateBp,
    swntq_fixed: rule.swntqFee.fixed,
    swntq_min: rule.swntqFee.min ?? null,
    swntq_max: rule.swntqFee.max ?? null,
    swntq_payer: rule.swntqFeePayer,
    customer_share_bp: rule.customerShareBp ?? null,
    post_model: pf.model,
    post_rate_bp: pf.model === 'own_rate' ? pf.rateBp : null,
    post_min: pf.model === 'own_rate' ? (pf.min ?? null) : null,
    post_max: pf.model === 'own_rate' ? (pf.max ?? null) : null,
    post_tier_size: pf.model === 'own_rate' ? (pf.tierSize ?? null) : null,
    post_paid_by: pf.model === 'own_rate' ? pf.paidBy : null,
    post_share_bp: pf.model === 'share_of_swntq_fee' ? pf.shareBp : null,
    vat_rate_bp: rule.vatRateBp,
    valid_from: rule.validFrom,
    valid_to: rule.validTo ?? null,
  };
}
