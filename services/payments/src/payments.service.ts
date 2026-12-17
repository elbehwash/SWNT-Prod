/**
 * Payments: one state machine for QR, in-app approval and payment links.
 *
 *   create (merchant)  -> awaiting_payer, fees quoted from the active fee rule
 *   confirm (customer) -> processing -> Egypt Post payment/execute
 *        status 0      -> succeeded, ledger entry + outbox event in one transaction
 *        rejection     -> failed (nothing was debited)
 *        unreachable   -> failed (nothing was sent)
 *        timeout       -> unknown: never executed again; resolved by status inquiry
 *                         (or, if agreed with Post, by reversing the same TrxId)
 *   refund (merchant)  -> payment/reverse on the original TrxId, mirror ledger entry
 */
import { createHmac, randomUUID } from 'node:crypto';
import type { Pool, PoolClient } from '@swntq/db';
import { withTransaction } from '@swntq/db';
import {
  PostError,
  PostOperationUnavailableError,
  PostOutcomeUnknownError,
  type EgyptPostGateway,
} from '@swntq/egypt-post';
import { FeeError, quote as quoteFees, type FeeBreakdown } from '@swntq/fees';
import { businessDate, capturedPaymentLines, Ledger } from '@swntq/ledger';
import { toDecimalString } from '@swntq/money';
import type { Config } from './config.js';
import { FieldCrypto, randomToken, safeEqual } from './crypto.js';
import type { CustomersService } from './customers.service.js';
import { AppError } from './errors.js';
import { loadActiveRules } from './fee-rules.repo.js';
import { postErrorToApp, rejectionReason } from './post-errors.js';
import { assertTransition, type PaymentStatus } from './state.js';

export type Method = 'qr' | 'approval' | 'link';

export interface Merchant {
  id: string;
  name: string;
  name_ar: string | null;
  category: string;
  plan_id: string | null;
  status: string;
}

export interface IntentRow {
  id: string;
  merchant_id: string;
  method: Method;
  status: PaymentStatus;
  amount: number;
  currency: string;
  reference: string | null;
  description: string | null;
  approval_phone_hash: string | null;
  link_token: string | null;
  customer_id: string | null;
  linked_account_id: string | null;
  fee_rule_id: string;
  fee_rule_version: number;
  customer_pays: number;
  merchant_receives: number;
  swntq_fee_gross: number;
  swntq_fee_from_customer: number;
  vat: number;
  vat_from_customer: number;
  post_fee: number;
  post_fee_from_customer: number;
  swntq_net: number;
  expires_at: Date;
  post_ref: string | null;
  ledger_entry_id: string | null;
  payout_id: string | null;
  failure_code: string | null;
  failure_message: string | null;
  resolve_attempts: number;
  created_at: Date;
  updated_at: Date;
  confirmed_at: Date | null;
  completed_at: Date | null;
}

export interface CreatePaymentInput {
  amount: number; // piastres
  method: Method;
  reference?: string;
  description?: string;
  customer_phone?: string; // approval only
}

export class PaymentsService {
  constructor(
    private readonly pool: Pool,
    private readonly ledger: Ledger,
    private readonly post: EgyptPostGateway,
    private readonly customers: CustomersService,
    private readonly crypto: FieldCrypto,
    private readonly config: Config,
    private readonly now: () => Date = () => new Date(),
  ) {}

  // ----------------------------------------------------------- fees

  async quote(merchant: Merchant, amount: number, method: Method): Promise<FeeBreakdown> {
    const at = this.now();
    try {
      return quoteFees(await loadActiveRules(this.pool, at), {
        amount,
        method,
        merchantId: merchant.id,
        planId: merchant.plan_id,
        merchantCategory: merchant.category,
        at,
      });
    } catch (e) {
      if (e instanceof FeeError) throw new AppError('fee_error', e.message);
      throw e;
    }
  }

  // ----------------------------------------------------------- merchant side

  async create(merchant: Merchant, input: CreatePaymentInput): Promise<IntentRow> {
    if (merchant.status !== 'active') throw new AppError('forbidden', 'merchant is suspended');
    let approvalHash: string | null = null;
    if (input.method === 'approval') {
      if (!input.customer_phone)
        throw new AppError('validation_failed', 'customer_phone is required for approval payments');
      approvalHash = this.customers.phoneHash(input.customer_phone);
    }
    const fees = await this.quote(merchant, input.amount, input.method);
    if (fees.customerPays > this.config.LIMIT_PER_PAYMENT) throw new AppError('limit_exceeded');
    const id = randomUUID();
    const ttl =
      input.method === 'link' ? this.config.LINK_TTL_SECONDS : this.config.PAYMENT_TTL_SECONDS;
    const expiresAt = new Date(this.now().getTime() + ttl * 1000);
    const r = await this.pool.query<IntentRow>(
      `INSERT INTO payments.payment_intents
        (id, merchant_id, method, status, amount, reference, description, approval_phone_hash, link_token,
         fee_rule_id, fee_rule_version, customer_pays, merchant_receives, swntq_fee_gross,
         swntq_fee_from_customer, vat, vat_from_customer, post_fee, post_fee_from_customer, swntq_net,
         expires_at, created_at, updated_at)
       VALUES ($1,$2,$3,'awaiting_payer',$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20,$21,$21)
       RETURNING *`,
      [
        id,
        merchant.id,
        input.method,
        input.amount,
        input.reference ?? null,
        input.description ?? null,
        approvalHash,
        input.method === 'link' ? randomToken(16) : null,
        fees.ruleId,
        fees.ruleVersion,
        fees.customerPays,
        fees.merchantReceives,
        fees.swntqFeeGross,
        fees.swntqFeeFromCustomer,
        fees.vat,
        fees.vatFromCustomer,
        fees.postFee,
        fees.postFeeFromCustomer,
        fees.swntqNet,
        expiresAt,
        this.now(),
      ],
    );
    const row = r.rows[0]!;
    await this.emit(this.pool, 'payment.created', row);
    return row;
  }

  async getForMerchant(merchantId: string, id: string): Promise<IntentRow> {
    const r = await this.pool.query<IntentRow>(
      'SELECT * FROM payments.payment_intents WHERE id = $1 AND merchant_id = $2',
      [id, merchantId],
    );
    if (!r.rows[0]) throw new AppError('not_found', 'payment not found');
    return this.expireIfDue(r.rows[0]);
  }

  async listForMerchant(
    merchantId: string,
    opts: { limit: number; cursor?: string; status?: PaymentStatus },
  ): Promise<{ data: IntentRow[]; next_cursor: string | null }> {
    let after: { t: string; id: string } | null = null;
    if (opts.cursor) {
      try {
        after = JSON.parse(Buffer.from(opts.cursor, 'base64url').toString('utf8'));
      } catch {
        throw new AppError('validation_failed', 'bad cursor');
      }
    }
    const r = await this.pool.query<IntentRow>(
      `SELECT * FROM payments.payment_intents
        WHERE merchant_id = $1
          AND ($2::text IS NULL OR status = $2)
          AND ($3::timestamptz IS NULL OR (created_at, id) < ($3::timestamptz, $4::uuid))
        ORDER BY created_at DESC, id DESC LIMIT $5`,
      [merchantId, opts.status ?? null, after?.t ?? null, after?.id ?? null, opts.limit + 1],
    );
    const rows = r.rows.slice(0, opts.limit);
    const last = rows[rows.length - 1];
    const next =
      r.rows.length > opts.limit && last
        ? Buffer.from(JSON.stringify({ t: last.created_at.toISOString(), id: last.id })).toString(
            'base64url',
          )
        : null;
    return { data: rows, next_cursor: next };
  }

  async cancel(merchantId: string, id: string): Promise<IntentRow> {
    return withTransaction(this.pool, async (tx) => {
      const p = await this.lock(tx, id);
      if (!p || p.merchant_id !== merchantId) throw new AppError('not_found', 'payment not found');
      if (p.status === 'cancelled') return p;
      this.transition(p.status, 'cancelled');
      const row = await this.update(tx, id, { status: 'cancelled', completed_at: this.now() });
      await this.emit(tx, 'payment.cancelled', row);
      return row;
    });
  }

  /** Full refund by reversal at Egypt Post (same day, before the merchant payout). */
  async refund(merchantId: string, id: string): Promise<IntentRow> {
    const p = await this.getForMerchant(merchantId, id);
    if (p.status === 'refunded') return p;
    if (p.status !== 'succeeded') throw new AppError('invalid_state', `payment is ${p.status}`);
    if (p.payout_id) {
      throw new AppError(
        'not_supported',
        'refunds after the merchant payout need Post’s credit operation (Release 2)',
      );
    }
    const regId = p.customer_id ? await this.customers.regId(p.customer_id) : null;
    if (!regId) throw new AppError('invalid_state', 'payer registration missing');

    const attemptId = randomUUID();
    await this.attempt(this.pool, attemptId, id, 'reverse');
    let result;
    try {
      result = await this.post.reverse({ msgId: attemptId, regId, orgTransId: id });
    } catch (e) {
      await this.finishAttempt(
        this.pool,
        attemptId,
        e instanceof PostOutcomeUnknownError ? 'unknown' : 'unavailable',
        { detail: (e as Error).message },
      );
      if (e instanceof PostError) throw postErrorToApp(e);
      throw e;
    }
    if (result.outcome !== 'reversed') {
      await this.finishAttempt(
        this.pool,
        attemptId,
        result.outcome === 'reference_not_found' ? 'not_found' : 'rejected',
        { status: result.status, detail: result.cause },
      );
      throw new AppError(
        'invalid_state',
        `Egypt Post did not reverse the payment (status ${result.status}: ${result.cause})`,
      );
    }
    return withTransaction(this.pool, async (tx) => {
      await this.finishAttempt(tx, attemptId, 'succeeded', { status: result.status });
      const cur = (await this.lock(tx, id))!;
      if (cur.status === 'refunded') return cur;
      this.transition(cur.status, 'refunded');
      await this.ledger.reverse(
        cur.ledger_entry_id!,
        {
          idempotencyKey: `payment:${id}:reversed`,
          kind: 'payment.reversed',
          effectiveDate: businessDate(this.now()),
        },
        tx,
      );
      const row = await this.update(tx, id, { status: 'refunded', completed_at: this.now() });
      await this.emit(tx, 'payment.refunded', row);
      return row;
    });
  }

  // ----------------------------------------------------------- customer side

  /** Find a payment from a scanned QR, a link token, or (approval) its id. */
  async findForCustomer(
    customerId: string,
    ref: { qr?: string; link_token?: string; id?: string },
  ): Promise<IntentRow & { merchant_name: string; merchant_name_ar: string | null }> {
    let id: string | undefined;
    if (ref.qr) {
      const parsed = this.parseQr(ref.qr);
      if (!parsed) throw new AppError('not_found', 'not a Swntq QR code');
      id = parsed.id;
      const p = await this.pool.query<IntentRow>(
        'SELECT * FROM payments.payment_intents WHERE id = $1',
        [id],
      );
      const row = p.rows[0];
      if (!row || row.method !== 'qr' || !safeEqual(this.qrSignature(row), parsed.sig)) {
        throw new AppError('not_found', 'not a valid Swntq QR code');
      }
    } else if (ref.link_token) {
      const p = await this.pool.query<{ id: string }>(
        'SELECT id FROM payments.payment_intents WHERE link_token = $1',
        [ref.link_token],
      );
      id = p.rows[0]?.id;
    } else if (ref.id) {
      id = ref.id;
    }
    if (!id) throw new AppError('not_found', 'payment not found');
    const r = await this.pool.query<
      IntentRow & { merchant_name: string; merchant_name_ar: string | null }
    >(
      `SELECT p.*, m.name AS merchant_name, m.name_ar AS merchant_name_ar
         FROM payments.payment_intents p JOIN payments.merchants m ON m.id = p.merchant_id WHERE p.id = $1`,
      [id],
    );
    const row = r.rows[0];
    if (!row) throw new AppError('not_found', 'payment not found');
    if (row.method === 'approval' && !(await this.isApprovalFor(row, customerId))) {
      throw new AppError('not_found', 'payment not found');
    }
    if (row.customer_id && row.customer_id !== customerId)
      throw new AppError('not_found', 'payment not found');
    return {
      ...(await this.expireIfDue(row)),
      merchant_name: row.merchant_name,
      merchant_name_ar: row.merchant_name_ar,
    };
  }

  async pendingApprovals(customerId: string) {
    const r = await this.pool.query<{ phone_hash: string }>(
      'SELECT phone_hash FROM payments.customers WHERE id = $1',
      [customerId],
    );
    const hash = r.rows[0]?.phone_hash;
    if (!hash) return [];
    const p = await this.pool.query<
      IntentRow & { merchant_name: string; merchant_name_ar: string | null }
    >(
      `SELECT p.*, m.name AS merchant_name, m.name_ar AS merchant_name_ar
         FROM payments.payment_intents p JOIN payments.merchants m ON m.id = p.merchant_id
        WHERE p.approval_phone_hash = $1 AND p.status = 'awaiting_payer' AND p.expires_at > $2
        ORDER BY p.created_at DESC`,
      [hash, this.now()],
    );
    return p.rows;
  }

  private async isApprovalFor(row: IntentRow, customerId: string): Promise<boolean> {
    const r = await this.pool.query<{ phone_hash: string }>(
      'SELECT phone_hash FROM payments.customers WHERE id = $1',
      [customerId],
    );
    return !!r.rows[0] && r.rows[0].phone_hash === row.approval_phone_hash;
  }

  /** The customer approves with their PIN; Swntq debits their Egypt Post account. */
  async confirm(
    customerId: string,
    id: string,
    input: { account_id?: string; pin?: string },
  ): Promise<IntentRow> {
    await this.customers.verifyPin(customerId, input.pin);
    const regId = await this.customers.regId(customerId);
    if (!regId) throw new AppError('account_not_eligible', 'link your Egypt Post account first');

    const attemptId = randomUUID();
    const prepared = await withTransaction(this.pool, async (tx) => {
      const p = await this.lock(tx, id);
      if (!p) throw new AppError('not_found', 'payment not found');
      if (p.method === 'approval' && !(await this.isApprovalFor(p, customerId)))
        throw new AppError('not_found', 'payment not found');
      if (p.status !== 'awaiting_payer')
        throw new AppError('invalid_state', `payment is ${p.status}`);
      if (p.expires_at <= this.now()) {
        await this.update(tx, id, { status: 'expired', completed_at: this.now() });
        throw new AppError('payment_expired');
      }
      const acct = await tx.query<{ id: string; account_number_enc: string; eligible: boolean }>(
        `SELECT id, account_number_enc, eligible FROM payments.linked_accounts
          WHERE customer_id = $1 AND removed_at IS NULL AND (($2::uuid IS NULL AND is_default) OR id = $2::uuid)`,
        [customerId, input.account_id ?? null],
      );
      const account = acct.rows[0];
      if (!account) throw new AppError('not_found', 'account not found');
      if (!account.eligible) throw new AppError('account_not_eligible');
      await this.checkDailyLimit(tx, customerId, p.customer_pays);

      this.transition(p.status, 'processing');
      const row = await this.update(tx, id, {
        status: 'processing',
        customer_id: customerId,
        linked_account_id: account.id,
        confirmed_at: this.now(),
      });
      await this.attempt(tx, attemptId, id, 'execute');
      return { row, acctNum: this.crypto.decrypt(account.account_number_enc) };
    });

    const p = prepared.row;
    try {
      const result = await this.post.execute({
        msgId: attemptId,
        trxId: p.id,
        regId,
        acctNum: prepared.acctNum,
        trnsCode: this.config.POST_TRNS_CODE,
        operationCode: this.config.POST_OPERATION_CODE,
        amount: p.customer_pays,
        beneficiaryFees: p.post_fee,
        companyFees: p.swntq_fee_gross + p.vat,
      });
      if (result.outcome === 'succeeded') {
        return await this.capture(id, result.refNum!, attemptId, result.status);
      }
      return await this.fail(
        id,
        attemptId,
        'rejected',
        result.status,
        rejectionReason(result.status),
      );
    } catch (e) {
      if (e instanceof PostOutcomeUnknownError) {
        return withTransaction(this.pool, async (tx) => {
          await this.finishAttempt(tx, attemptId, 'unknown', { detail: e.message });
          const cur = (await this.lock(tx, id))!;
          if (cur.status !== 'processing') return cur;
          const row = await this.update(tx, id, { status: 'unknown' });
          await this.emit(tx, 'payment.unknown', row);
          return row;
        });
      }
      if (e instanceof PostError) {
        // not sent (unreachable / circuit open): safe to fail now
        return this.fail(id, attemptId, 'unavailable', null, {
          code: 'post_unavailable',
          message: 'Swntq payments are temporarily unavailable, please use another method',
          message_ar: 'مدفوعات سونتك غير متاحة مؤقتًا، يرجى استخدام وسيلة أخرى',
        });
      }
      throw e;
    }
  }

  private async checkDailyLimit(tx: PoolClient, customerId: string, amount: number) {
    const day = businessDate(this.now());
    const r = await tx.query<{ total: number }>(
      `SELECT coalesce(sum(customer_pays), 0)::bigint AS total FROM payments.payment_intents
        WHERE customer_id = $1 AND status IN ('processing', 'unknown', 'succeeded')
          AND (confirmed_at AT TIME ZONE 'Africa/Cairo')::date = $2::date`,
      [customerId, day],
    );
    if (r.rows[0]!.total + amount > this.config.LIMIT_PER_DAY) {
      throw new AppError('limit_exceeded', 'daily limit reached');
    }
  }

  /** Post confirmed the debit: one transaction for state, ledger and outbox. */
  private async capture(
    id: string,
    refNum: string,
    attemptId: string | null,
    postStatus: number | null,
  ): Promise<IntentRow> {
    return withTransaction(this.pool, async (tx) => {
      if (attemptId)
        await this.finishAttempt(tx, attemptId, 'succeeded', { status: postStatus, ref: refNum });
      const p = (await this.lock(tx, id))!;
      if (p.status === 'succeeded') return p;
      this.transition(p.status, 'succeeded');
      const entry = await this.ledger.post(
        {
          idempotencyKey: `payment:${id}:captured`,
          kind: 'payment.captured',
          effectiveDate: businessDate(this.now()),
          paymentId: id,
          postRef: refNum,
          metadata: {
            trxId: id,
            merchantId: p.merchant_id,
            feeRule: `${p.fee_rule_id}@${p.fee_rule_version}`,
          },
          lines: capturedPaymentLines(
            p.merchant_id,
            {
              customerPays: p.customer_pays,
              merchantReceives: p.merchant_receives,
              postFee: p.post_fee,
              swntqNet: p.swntq_net,
              vat: p.vat,
            },
            { postFeeDeductedAtSource: this.config.POST_FEE_DEDUCTED_AT_SOURCE },
          ),
        },
        tx,
      );
      const row = await this.update(tx, id, {
        status: 'succeeded',
        post_ref: refNum,
        ledger_entry_id: entry.id,
        completed_at: this.now(),
        failure_code: null,
        failure_message: null,
      });
      await this.emit(tx, 'payment.succeeded', row);
      return row;
    });
  }

  private async fail(
    id: string,
    attemptId: string | null,
    outcome: 'rejected' | 'unavailable' | 'not_found',
    postStatus: number | null,
    reason: { code: string; message: string; message_ar?: string },
  ): Promise<IntentRow> {
    return withTransaction(this.pool, async (tx) => {
      if (attemptId)
        await this.finishAttempt(tx, attemptId, outcome, {
          status: postStatus,
          detail: reason.message,
        });
      const p = (await this.lock(tx, id))!;
      if (p.status === 'failed') return p;
      this.transition(p.status, 'failed');
      const row = await this.update(tx, id, {
        status: 'failed',
        failure_code: reason.code,
        failure_message: reason.message,
        completed_at: this.now(),
      });
      await this.emit(tx, 'payment.failed', row);
      return row;
    });
  }

  // ----------------------------------------------------------- unknown resolution & expiry

  /**
   * Resolve payments left Unknown by a timeout. Never calls execute again.
   * 1. Status inquiry, when Post offers it.
   * 2. Otherwise, only if enabled and agreed with Post: reverse the same TrxId
   *    (status 15 = never happened; status 0 = happened and is now undone).
   */
  async resolveUnknown(limit = 50): Promise<{ resolved: number; still_unknown: number }> {
    const cutoff = new Date(
      this.now().getTime() - this.config.UNKNOWN_RESOLVE_AFTER_SECONDS * 1000,
    );
    const claimed = await this.pool.query<IntentRow>(
      `UPDATE payments.payment_intents SET resolver_lease_until = $3, resolve_attempts = resolve_attempts + 1
        WHERE id IN (SELECT id FROM payments.payment_intents
                      WHERE status = 'unknown' AND updated_at <= $1
                        AND (resolver_lease_until IS NULL OR resolver_lease_until < $2)
                      ORDER BY updated_at LIMIT $4 FOR UPDATE SKIP LOCKED)
        RETURNING *`,
      [cutoff, this.now(), new Date(this.now().getTime() + 60_000), limit],
    );
    let resolved = 0;
    for (const p of claimed.rows) {
      try {
        if (await this.resolveOne(p)) resolved++;
      } catch (e) {
        console.error(
          JSON.stringify({
            level: 'error',
            msg: 'unknown payment resolution failed',
            payment_id: p.id,
            error: (e as Error).message,
          }),
        );
      }
      if (p.resolve_attempts >= 5) {
        console.warn(
          JSON.stringify({
            level: 'warn',
            msg: 'payment still unknown after 5 attempts: operations alert',
            payment_id: p.id,
          }),
        );
      }
    }
    return { resolved, still_unknown: claimed.rows.length - resolved };
  }

  private async resolveOne(p: IntentRow): Promise<boolean> {
    const caps = this.post.capabilities();
    if (caps.statusInquiry) {
      const attemptId = randomUUID();
      await this.attempt(this.pool, attemptId, p.id, 'status');
      let st;
      try {
        st = await this.post.statusInquiry({ msgId: attemptId, trxId: p.id });
      } catch (e) {
        if (!(e instanceof PostOperationUnavailableError)) {
          await this.finishAttempt(this.pool, attemptId, 'error', { detail: (e as Error).message });
          return false;
        }
        await this.finishAttempt(this.pool, attemptId, 'error', {
          detail: 'status inquiry not offered',
        });
        return this.resolveByReversal(p);
      }
      if (st.state === 'done' && st.refNum) {
        await this.capture(p.id, st.refNum, attemptId, 0);
        return true;
      }
      await this.fail(p.id, attemptId, 'not_found', null, {
        code: st.state === 'reversed' ? 'reversed_by_post' : 'not_processed_by_post',
        message: 'Egypt Post confirmed the payment did not go through',
        message_ar: 'أكد البريد المصري أن عملية الدفع لم تتم',
      });
      return true;
    }
    return this.resolveByReversal(p);
  }

  private async resolveByReversal(p: IntentRow): Promise<boolean> {
    if (!this.config.UNKNOWN_REVERSE_FALLBACK) return false;
    const regId = p.customer_id ? await this.customers.regId(p.customer_id) : null;
    if (!regId) return false;
    const attemptId = randomUUID();
    await this.attempt(this.pool, attemptId, p.id, 'reverse');
    let r;
    try {
      r = await this.post.reverse({ msgId: attemptId, regId, orgTransId: p.id });
    } catch (e) {
      await this.finishAttempt(this.pool, attemptId, 'error', { detail: (e as Error).message });
      return false;
    }
    if (r.outcome === 'reversed' || r.outcome === 'reference_not_found') {
      await this.fail(
        p.id,
        attemptId,
        r.outcome === 'reversed' ? 'rejected' : 'not_found',
        r.status,
        {
          code: r.outcome === 'reversed' ? 'reversed_after_timeout' : 'not_processed_by_post',
          message: 'The payment could not be confirmed and was not charged; please try again',
          message_ar: 'تعذر تأكيد الدفع ولم يتم الخصم، يرجى المحاولة مرة أخرى',
        },
      );
      return true;
    }
    await this.finishAttempt(this.pool, attemptId, 'rejected', {
      status: r.status,
      detail: r.cause,
    });
    return false;
  }

  async expireStale(): Promise<number> {
    const r = await this.pool.query<IntentRow>(
      `UPDATE payments.payment_intents SET status = 'expired', completed_at = $1, updated_at = $1
        WHERE status = 'awaiting_payer' AND expires_at <= $1 RETURNING *`,
      [this.now()],
    );
    for (const row of r.rows) await this.emit(this.pool, 'payment.expired', row);
    return r.rowCount ?? 0;
  }

  private async expireIfDue<T extends IntentRow>(row: T): Promise<T> {
    if (row.status === 'awaiting_payer' && row.expires_at <= this.now()) {
      const r = await this.pool.query<IntentRow>(
        `UPDATE payments.payment_intents SET status = 'expired', completed_at = $2, updated_at = $2
          WHERE id = $1 AND status = 'awaiting_payer' RETURNING *`,
        [row.id, this.now()],
      );
      if (r.rows[0]) return { ...row, ...r.rows[0] };
    }
    return row;
  }

  // ----------------------------------------------------------- views

  qrSignature(p: Pick<IntentRow, 'id' | 'amount' | 'expires_at'>): string {
    return createHmac('sha256', this.config.JWT_SECRET)
      .update(`qr:${p.id}:${p.amount}:${p.expires_at.toISOString()}`)
      .digest('base64url')
      .slice(0, 22);
  }

  qrPayload(p: IntentRow): string {
    return `SWNTQ1:${p.id}:${this.qrSignature(p)}`;
  }

  parseQr(qr: string): { id: string; sig: string } | null {
    const m = /^SWNTQ1:([0-9a-f-]{36}):([A-Za-z0-9_-]{22})$/.exec(qr.trim());
    return m ? { id: m[1]!, sig: m[2]! } : null;
  }

  view(p: IntentRow, audience: 'merchant' | 'customer') {
    const money = (v: number) => ({ amount: v, display: toDecimalString(v) });
    return {
      id: p.id,
      object: 'payment',
      status: p.status,
      method: p.method,
      amount: p.amount,
      currency: p.currency,
      reference: p.reference,
      description: p.description,
      customer_pays: p.customer_pays,
      ...(audience === 'merchant' ? { merchant_receives: p.merchant_receives } : {}),
      fees: {
        rule: `${p.fee_rule_id}@${p.fee_rule_version}`,
        swntq_fee_from_customer: p.swntq_fee_from_customer,
        vat_from_customer: p.vat_from_customer,
        post_fee_from_customer: p.post_fee_from_customer,
        ...(audience === 'merchant'
          ? {
              swntq_fee: p.swntq_fee_gross,
              vat: p.vat,
              post_fee: p.post_fee,
              swntq_fee_to_merchant:
                p.swntq_fee_gross - p.swntq_fee_from_customer + (p.vat - p.vat_from_customer),
            }
          : {}),
      },
      display: { amount: money(p.amount).display, customer_pays: money(p.customer_pays).display },
      expires_at: p.expires_at.toISOString(),
      created_at: p.created_at.toISOString(),
      completed_at: p.completed_at?.toISOString() ?? null,
      post_ref: p.post_ref,
      failure: p.failure_code ? { code: p.failure_code, message: p.failure_message } : null,
      ...(audience === 'merchant' && p.method === 'qr' && p.status === 'awaiting_payer'
        ? { qr_payload: this.qrPayload(p) }
        : {}),
      ...(audience === 'merchant' && p.method === 'link' && p.link_token
        ? { payment_url: `${this.config.PUBLIC_PAY_URL}/l/${p.link_token}` }
        : {}),
    };
  }

  // ----------------------------------------------------------- helpers

  private transition(from: PaymentStatus, to: PaymentStatus) {
    try {
      assertTransition(from, to);
    } catch {
      throw new AppError('invalid_state', `payment is ${from}`);
    }
  }

  private async lock(tx: PoolClient, id: string): Promise<IntentRow | null> {
    const r = await tx.query<IntentRow>(
      'SELECT * FROM payments.payment_intents WHERE id = $1 FOR UPDATE',
      [id],
    );
    return r.rows[0] ?? null;
  }

  private async update(tx: PoolClient, id: string, fields: Partial<IntentRow>): Promise<IntentRow> {
    const keys = Object.keys(fields);
    const sets = keys.map((k, i) => `${k} = $${i + 2}`).join(', ');
    const r = await tx.query<IntentRow>(
      `UPDATE payments.payment_intents SET ${sets}, updated_at = $${keys.length + 2} WHERE id = $1 RETURNING *`,
      [id, ...keys.map((k) => (fields as Record<string, unknown>)[k]), this.now()],
    );
    return r.rows[0]!;
  }

  private async attempt(
    db: Pick<Pool, 'query'>,
    id: string,
    paymentId: string,
    step: 'execute' | 'reverse' | 'status' | 'credit',
  ) {
    await db.query(
      'INSERT INTO payments.payment_attempts (id, payment_id, step) VALUES ($1, $2, $3)',
      [id, paymentId, step],
    );
  }

  private async finishAttempt(
    db: Pick<Pool, 'query'>,
    id: string,
    outcome: string,
    o: { status?: number | null; ref?: string; detail?: string } = {},
  ) {
    await db.query(
      `UPDATE payments.payment_attempts SET outcome = $2, post_status = $3, post_ref = $4, detail = $5, finished_at = now()
        WHERE id = $1`,
      [id, outcome, o.status ?? null, o.ref ?? null, o.detail ?? null],
    );
  }

  private async emit(db: Pick<Pool, 'query'>, topic: string, p: IntentRow) {
    await db.query('INSERT INTO payments.outbox (topic, key, payload) VALUES ($1, $2, $3)', [
      topic,
      p.id,
      JSON.stringify({
        payment_id: p.id,
        merchant_id: p.merchant_id,
        status: p.status,
        method: p.method,
        amount: p.amount,
        customer_pays: p.customer_pays,
        merchant_receives: p.merchant_receives,
        swntq_fee: p.swntq_fee_gross,
        vat: p.vat,
        post_fee: p.post_fee,
        post_ref: p.post_ref,
        reference: p.reference,
        at: this.now().toISOString(),
      }),
    ]);
  }
}
