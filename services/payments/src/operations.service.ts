/**
 * Back-office jobs: daily merchant payouts and daily reconciliation with Egypt
 * Post. Both need Post operations that do not exist yet (credit from the
 * transit account, daily statement); against real Post they report that
 * clearly, against the simulator they run end to end. In production these run
 * as scheduled workflows (Temporal in a later increment); here they are admin
 * API calls and safe to re-run.
 */
import { randomUUID } from 'node:crypto';
import type { Pool } from '@swntq/db';
import { withTransaction } from '@swntq/db';
import { PostError, type EgyptPostGateway } from '@swntq/egypt-post';
import { ACCOUNTS, Ledger, merchantPayoutLines } from '@swntq/ledger';
import { FieldCrypto } from './crypto.js';
import { AppError } from './errors.js';
import { postErrorToApp } from './post-errors.js';
import { reconcile, type ExpectedMovement } from './reconcile.js';

export class OperationsService {
  constructor(
    private readonly pool: Pool,
    private readonly ledger: Ledger,
    private readonly post: EgyptPostGateway,
    private readonly crypto: FieldCrypto,
  ) {}

  /**
   * Pay each merchant, in one Post credit, the net of its succeeded payments
   * captured on or before `businessDate` that were not paid out yet.
   */
  async runPayouts(businessDate: string) {
    if (!this.post.capabilities().credit) {
      throw new AppError(
        'post_operation_unavailable',
        'merchant payouts need Egypt Post’s credit operation, which is not offered yet',
      );
    }
    const merchants = await this.pool.query<{
      merchant_id: string;
      payout_account_enc: string | null;
    }>(
      `SELECT DISTINCT p.merchant_id, m.payout_account_enc
         FROM payments.payment_intents p JOIN payments.merchants m ON m.id = p.merchant_id
        WHERE p.status = 'succeeded' AND p.payout_id IS NULL
          AND (p.completed_at AT TIME ZONE 'Africa/Cairo')::date <= $1::date`,
      [businessDate],
    );
    const results = [];
    for (const m of merchants.rows) {
      if (!m.payout_account_enc) {
        results.push({
          merchant_id: m.merchant_id,
          status: 'skipped',
          reason: 'no payout account on file',
        });
        continue;
      }
      results.push(
        await this.payoutMerchant(
          m.merchant_id,
          this.crypto.decrypt(m.payout_account_enc),
          businessDate,
        ),
      );
    }
    return { business_date: businessDate, payouts: results };
  }

  private async payoutMerchant(merchantId: string, acctNum: string, businessDate: string) {
    // 1. reserve the payments for this payout (idempotent per merchant and day)
    const payout = await withTransaction(this.pool, async (tx) => {
      const existing = await tx.query<{
        id: string;
        amount: number;
        status: string;
        payment_count: number;
      }>(
        'SELECT id, amount, status, payment_count FROM payments.payouts WHERE merchant_id = $1 AND business_date = $2 FOR UPDATE',
        [merchantId, businessDate],
      );
      if (existing.rows[0]) return existing.rows[0];
      const id = randomUUID();
      const sum = await tx.query<{ amount: number; n: number }>(
        `WITH picked AS (
           UPDATE payments.payment_intents SET payout_id = $3
            WHERE merchant_id = $1 AND status = 'succeeded' AND payout_id IS NULL
              AND (completed_at AT TIME ZONE 'Africa/Cairo')::date <= $2::date
            RETURNING merchant_receives)
         SELECT coalesce(sum(merchant_receives), 0)::bigint AS amount, count(*)::int AS n FROM picked`,
        [merchantId, businessDate, id],
      );
      const { amount, n } = sum.rows[0]!;
      if (amount <= 0) return null;
      await tx.query(
        `INSERT INTO payments.payouts (id, merchant_id, business_date, amount, payment_count, status)
         VALUES ($1, $2, $3, $4, $5, 'pending')`,
        [id, merchantId, businessDate, amount, n],
      );
      return { id, amount, status: 'pending', payment_count: n };
    });
    if (!payout) return { merchant_id: merchantId, status: 'nothing_to_pay' };
    if (payout.status === 'paid')
      return {
        merchant_id: merchantId,
        payout_id: payout.id,
        status: 'paid',
        amount: payout.amount,
      };

    // 2. credit at Post with TrxId = payout id (a retry is the same transaction to Post)
    let result;
    try {
      result = await this.post.credit({
        msgId: randomUUID(),
        trxId: payout.id,
        acctNum,
        amount: payout.amount,
        narrative: `Swntq payout ${businessDate}`,
      });
    } catch (e) {
      await this.pool.query(
        `UPDATE payments.payouts SET status = 'unknown', failure_message = $2 WHERE id = $1`,
        [payout.id, (e as Error).message],
      );
      return {
        merchant_id: merchantId,
        payout_id: payout.id,
        status: 'unknown',
        reason: (e as Error).message,
      };
    }
    if (result.outcome !== 'succeeded') {
      await this.pool.query(
        `UPDATE payments.payouts SET status = 'failed', failure_message = $2 WHERE id = $1`,
        [payout.id, `${result.status}: ${result.cause}`],
      );
      return {
        merchant_id: merchantId,
        payout_id: payout.id,
        status: 'failed',
        reason: result.cause,
      };
    }
    // 3. book it
    await withTransaction(this.pool, async (tx) => {
      const entry = await this.ledger.post(
        {
          idempotencyKey: `payout:${payout.id}`,
          kind: 'payout',
          effectiveDate: businessDate,
          postRef: result.refNum,
          metadata: { trxId: payout.id, merchantId },
          lines: merchantPayoutLines(merchantId, payout.amount),
        },
        tx,
      );
      await tx.query(
        `UPDATE payments.payouts SET status = 'paid', post_ref = $2, ledger_entry_id = $3 WHERE id = $1`,
        [payout.id, result.refNum, entry.id],
      );
      await tx.query(
        `INSERT INTO payments.outbox (topic, key, payload) VALUES ('payout.paid', $1, $2)`,
        [
          payout.id,
          JSON.stringify({
            payout_id: payout.id,
            merchant_id: merchantId,
            amount: payout.amount,
            business_date: businessDate,
            post_ref: result.refNum,
          }),
        ],
      );
    });
    return {
      merchant_id: merchantId,
      payout_id: payout.id,
      status: 'paid',
      amount: payout.amount,
      payment_count: payout.payment_count,
    };
  }

  /** Movements Swntq's ledger made on the transit account on a business day, one per Post transaction. */
  async expectedMovements(businessDate: string): Promise<ExpectedMovement[]> {
    const r = await this.pool.query<{ trx_id: string; post_ref: string | null; net: number }>(
      `SELECT e.metadata->>'trxId' AS trx_id, e.post_ref,
              sum(CASE WHEN p.direction = 'D' THEN p.amount ELSE -p.amount END)::bigint AS net
         FROM ledger.entries e
         JOIN ledger.postings p ON p.entry_id = e.id
         JOIN ledger.accounts a ON a.id = p.account_id AND a.code = $2
        WHERE e.effective_date = $1 AND e.metadata ? 'trxId'
        GROUP BY e.id, e.metadata->>'trxId', e.post_ref
       UNION ALL
       SELECT o.metadata->>'trxId', e.post_ref,
              sum(CASE WHEN p.direction = 'D' THEN p.amount ELSE -p.amount END)::bigint
         FROM ledger.entries e
         JOIN ledger.entries o ON o.id = e.reverses_entry_id
         JOIN ledger.postings p ON p.entry_id = e.id
         JOIN ledger.accounts a ON a.id = p.account_id AND a.code = $2
        WHERE e.effective_date = $1 AND o.metadata ? 'trxId'
        GROUP BY e.id, o.metadata->>'trxId', e.post_ref`,
      [businessDate, ACCOUNTS.transit],
    );
    return r.rows
      .filter((x) => x.net !== 0)
      .map((x) => ({
        trxId: x.trx_id,
        postRef: x.post_ref,
        direction: x.net > 0 ? 'credit' : 'debit',
        amount: Math.abs(x.net),
      }));
  }

  async runReconciliation(businessDate: string) {
    let statement;
    try {
      statement = await this.post.statement({ date: businessDate });
    } catch (e) {
      if (e instanceof PostError) throw postErrorToApp(e);
      throw e;
    }
    const expected = await this.expectedMovements(businessDate);
    const { items, summary } = reconcile(expected, statement.lines);

    // Post debits with no Swntq record: usually a payment left Unknown after a timeout.
    const unknownIds = new Set(
      (
        await this.pool.query<{ id: string }>(
          `SELECT id FROM payments.payment_intents WHERE status = 'unknown' AND id::text = ANY($1)`,
          [items.filter((i) => i.result === 'missing_at_swntq' && i.trxId).map((i) => i.trxId!)],
        )
      ).rows.map((r) => r.id),
    );

    const fullSummary = {
      ...summary,
      opening_balance: statement.openingBalance,
      closing_balance: statement.closingBalance,
    };
    return withTransaction(this.pool, async (tx) => {
      const run = await tx.query<{ id: string; created_at: Date }>(
        `INSERT INTO payments.recon_runs (business_date, status, summary) VALUES ($1, $2, $3) RETURNING id, created_at`,
        [businessDate, summary.balanced ? 'balanced' : 'exceptions', JSON.stringify(fullSummary)],
      );
      const runId = run.rows[0]!.id;
      for (const i of items) {
        const note =
          i.result === 'missing_at_swntq' && i.trxId && unknownIds.has(i.trxId)
            ? 'linked to an unknown payment; will resolve by status inquiry'
            : i.result === 'missing_at_swntq'
              ? 'no Swntq record: post to suspense and open a high-priority case'
              : null;
        await tx.query(
          `INSERT INTO payments.recon_items (run_id, result, trx_id, direction, swntq_amount, post_amount, post_ref, note)
           VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
          [runId, i.result, i.trxId, i.direction, i.swntqAmount, i.postAmount, i.postRef, note],
        );
      }
      await tx.query(
        `INSERT INTO payments.outbox (topic, key, payload) VALUES ('reconciliation.completed', $1, $2)`,
        [
          businessDate,
          JSON.stringify({ run_id: runId, business_date: businessDate, ...fullSummary }),
        ],
      );
      return {
        run_id: runId,
        business_date: businessDate,
        status: summary.balanced ? 'balanced' : 'exceptions',
        summary: fullSummary,
        exceptions: items
          .filter((i) => i.result !== 'matched')
          .map((i) => ({
            ...i,
            linked_to_unknown_payment: !!(i.trxId && unknownIds.has(i.trxId)),
          })),
      };
    });
  }
}
