/** Back-office: merchants and fee rules (dated, versioned, two-person approval). */
import type { Pool } from '@swntq/db';
import { withTransaction } from '@swntq/db';
import { FeeError, validateRule, type FeeRule } from '@swntq/fees';
import { FieldCrypto, last4, newApiKey } from './crypto.js';
import { AppError } from './errors.js';
import { rowToRule, ruleToColumns, type FeeRuleRow } from './fee-rules.repo.js';

export interface NewMerchant {
  name: string;
  name_ar?: string;
  category: 'restaurant' | 'cafe' | 'pharmacy' | 'clothing' | 'retail' | 'other';
  plan_id?: string;
  payout_account_number?: string;
}

export class AdminService {
  constructor(
    private readonly pool: Pool,
    private readonly crypto: FieldCrypto,
  ) {}

  async createMerchant(input: NewMerchant) {
    const key = newApiKey();
    const r = await this.pool.query<{ id: string; created_at: Date }>(
      `INSERT INTO payments.merchants (name, name_ar, category, plan_id, api_key_hash, api_key_prefix, payout_account_enc, payout_account_last4)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8) RETURNING id, created_at`,
      [
        input.name,
        input.name_ar ?? null,
        input.category,
        input.plan_id ?? null,
        key.hash,
        key.prefix,
        input.payout_account_number ? this.crypto.encrypt(input.payout_account_number) : null,
        input.payout_account_number ? last4(input.payout_account_number) : null,
      ],
    );
    // The API key is shown once and stored only as a hash.
    return {
      id: r.rows[0]!.id,
      name: input.name,
      category: input.category,
      api_key: key.key,
      api_key_prefix: key.prefix,
    };
  }

  async listFeeRules() {
    const r = await this.pool.query<FeeRuleRow>(
      'SELECT * FROM payments.fee_rules ORDER BY id, version',
    );
    return r.rows.map((row) => ({
      ...ruleView(rowToRule(row)),
      status: row.status,
      created_by: row.created_by,
      approved_by: row.approved_by,
    }));
  }

  /**
   * Propose a new version of a fee rule (or a new rule). It takes effect from
   * valid_from once a different person approves it; the previous approved
   * version is closed at that moment. Past payments keep the version they used.
   */
  async proposeFeeRule(actor: string, id: string, rule: Omit<FeeRule, 'id' | 'version'>) {
    return withTransaction(this.pool, async (tx) => {
      await tx.query('SELECT pg_advisory_xact_lock(hashtextextended($1, 7))', [`fee_rule:${id}`]);
      const v = await tx.query<{ v: number }>(
        'SELECT coalesce(max(version), 0) + 1 AS v FROM payments.fee_rules WHERE id = $1',
        [id],
      );
      const version = v.rows[0]!.v;
      const full: FeeRule = { ...rule, id, version };
      try {
        validateRule(full);
      } catch (e) {
        if (e instanceof FeeError) throw new AppError('validation_failed', e.message);
        throw e;
      }
      const cols = ruleToColumns(full);
      const names = Object.keys(cols);
      await tx.query(
        `INSERT INTO payments.fee_rules (id, version, ${names.join(', ')}, status, created_by)
         VALUES ($1, $2, ${names.map((_, i) => `$${i + 3}`).join(', ')}, 'pending_approval', $${names.length + 3})`,
        [id, version, ...names.map((n) => (cols as Record<string, unknown>)[n]), actor],
      );
      return { id, version, status: 'pending_approval', created_by: actor };
    });
  }

  async approveFeeRule(actor: string, id: string, version: number) {
    return withTransaction(this.pool, async (tx) => {
      const r = await tx.query<FeeRuleRow>(
        'SELECT * FROM payments.fee_rules WHERE id = $1 AND version = $2 FOR UPDATE',
        [id, version],
      );
      const row = r.rows[0];
      if (!row) throw new AppError('not_found', 'fee rule version not found');
      if (row.status !== 'pending_approval')
        throw new AppError('invalid_state', `rule is ${row.status}`);
      if (row.created_by === actor)
        throw new AppError(
          'approval_required',
          'the person who proposed a fee change cannot approve it',
        );
      // close the currently approved versions of this rule at the new version's start
      await tx.query(
        `UPDATE payments.fee_rules SET valid_to = $3
          WHERE id = $1 AND version <> $2 AND status = 'approved' AND (valid_to IS NULL OR valid_to > $3)`,
        [id, version, row.valid_from],
      );
      await tx.query(
        `UPDATE payments.fee_rules SET status = 'approved', approved_by = $3, approved_at = now() WHERE id = $1 AND version = $2`,
        [id, version, actor],
      );
      return { id, version, status: 'approved', approved_by: actor, valid_from: row.valid_from };
    });
  }

  async rejectFeeRule(actor: string, id: string, version: number) {
    const r = await this.pool.query(
      `UPDATE payments.fee_rules SET status = 'rejected', approved_by = $3, approved_at = now()
        WHERE id = $1 AND version = $2 AND status = 'pending_approval' AND created_by <> $3`,
      [id, version, actor],
    );
    if (!r.rowCount) throw new AppError('invalid_state', 'rule is not pending, or you proposed it');
    return { id, version, status: 'rejected' };
  }
}

export function ruleView(r: FeeRule) {
  return {
    id: r.id,
    version: r.version,
    name: r.name,
    scope: r.scope,
    min_amount: r.minAmount ?? null,
    max_amount: r.maxAmount ?? null,
    swntq_fee: r.swntqFee,
    swntq_fee_payer: r.swntqFeePayer,
    customer_share_bp: r.customerShareBp ?? null,
    post_fee: r.postFee,
    vat_rate_bp: r.vatRateBp,
    valid_from: r.validFrom.toISOString(),
    valid_to: r.validTo?.toISOString() ?? null,
  };
}
