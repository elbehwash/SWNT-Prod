import {
  Body,
  Controller,
  Get,
  HttpCode,
  Inject,
  Param,
  Post,
  Query,
  Req,
  Res,
  UseGuards,
} from '@nestjs/common';
import type { Response } from 'express';
import { z } from 'zod';
import type { Pool } from '@swntq/db';
import type { EgyptPostGateway } from '@swntq/egypt-post';
import type { Ledger } from '@swntq/ledger';
import { parseEgp } from '@swntq/money';
import { AdminService, type NewMerchant } from './admin.service.js';
import { AdminGuard, CustomerGuard, MerchantGuard, type AuthedRequest } from './auth.js';
import type { CustomersService } from './customers.service.js';
import { AppError } from './errors.js';
import { sendStored } from './http.js';
import type { IdempotencyStore } from './idempotency.js';
import type { OperationsService } from './operations.service.js';
import type { PaymentsService } from './payments.service.js';
import { PAYMENT_STATUSES } from './state.js';
import {
  ADMIN,
  CUSTOMERS,
  IDEMPOTENCY,
  LEDGER,
  OPERATIONS,
  PAYMENTS,
  POOL,
  POST_GATEWAY,
} from './tokens.js';

const uuid = z.string().uuid();
const piastres = z.number().int().positive().max(1_000_000_000_000);
const day = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);

// ------------------------------------------------------------------ health

@Controller()
export class HealthController {
  constructor(
    @Inject(POOL) private readonly pool: Pool,
    @Inject(POST_GATEWAY) private readonly post: EgyptPostGateway,
  ) {}

  @Get('healthz')
  live() {
    return { ok: true };
  }

  @Get('readyz')
  async ready() {
    await this.pool.query('SELECT 1');
    return { ok: true, egypt_post_operations: this.post.capabilities() };
  }
}

// ------------------------------------------------------------------ merchant API

const createPaymentSchema = z
  .object({
    amount: piastres.describe('whole piastres'),
    method: z.enum(['qr', 'approval', 'link']),
    reference: z.string().max(64).optional(),
    description: z.string().max(200).optional(),
    customer_phone: z.string().max(20).optional(),
  })
  .strict();

@Controller('v1')
@UseGuards(MerchantGuard)
export class MerchantPaymentsController {
  constructor(
    @Inject(PAYMENTS) private readonly payments: PaymentsService,
    @Inject(IDEMPOTENCY) private readonly idem: IdempotencyStore,
  ) {}

  @Get('fees/quote')
  async quote(
    @Req() req: AuthedRequest,
    @Query('amount') amount: string,
    @Query('method') method: string,
  ) {
    const m = z.enum(['qr', 'approval', 'link']).parse(method);
    let a: number;
    try {
      a = parseEgp(amount ?? '');
    } catch {
      throw new AppError('validation_failed', 'amount must be in EGP, e.g. 500.00');
    }
    const f = await this.payments.quote(req.merchant!, a, m);
    return {
      amount: f.amount,
      customer_pays: f.customerPays,
      merchant_receives: f.merchantReceives,
      swntq_fee: f.swntqFeeGross,
      vat: f.vat,
      post_fee: f.postFee,
      rule: `${f.ruleId}@${f.ruleVersion}`,
    };
  }

  @Post('payments')
  async create(
    @Req() req: AuthedRequest,
    @Body() body: unknown,
    @Res({ passthrough: true }) res: Response,
  ) {
    const input = createPaymentSchema.parse(body);
    const out = await this.idem.run(
      `merchant:${req.merchant!.id}:create`,
      req.header('idempotency-key'),
      input,
      async () => {
        const p = await this.payments.create(req.merchant!, input);
        return { status: 201, body: this.payments.view(p, 'merchant') };
      },
    );
    return sendStored(res, out);
  }

  @Get('payments')
  async list(@Req() req: AuthedRequest, @Query() q: Record<string, string>) {
    const opts = z
      .object({
        limit: z.coerce.number().int().min(1).max(100).default(50),
        cursor: z.string().optional(),
        status: z.enum(PAYMENT_STATUSES).optional(),
      })
      .parse(q);
    const page = await this.payments.listForMerchant(req.merchant!.id, opts);
    return {
      object: 'list',
      data: page.data.map((p) => this.payments.view(p, 'merchant')),
      next_cursor: page.next_cursor,
    };
  }

  @Get('payments/:id')
  async get(@Req() req: AuthedRequest, @Param('id') id: string) {
    return this.payments.view(
      await this.payments.getForMerchant(req.merchant!.id, uuid.parse(id)),
      'merchant',
    );
  }

  @Post('payments/:id/cancel')
  @HttpCode(200)
  async cancel(@Req() req: AuthedRequest, @Param('id') id: string) {
    return this.payments.view(
      await this.payments.cancel(req.merchant!.id, uuid.parse(id)),
      'merchant',
    );
  }

  @Post('payments/:id/refund')
  async refund(
    @Req() req: AuthedRequest,
    @Param('id') id: string,
    @Body() body: unknown,
    @Res({ passthrough: true }) res: Response,
  ) {
    const pid = uuid.parse(id);
    const input = z
      .object({ reason: z.string().max(200).optional() })
      .strict()
      .parse(body ?? {});
    const out = await this.idem.run(
      `merchant:${req.merchant!.id}:refund:${pid}`,
      req.header('idempotency-key'),
      input,
      async () => ({
        status: 200,
        body: this.payments.view(await this.payments.refund(req.merchant!.id, pid), 'merchant'),
      }),
    );
    return sendStored(res, out);
  }
}

// ------------------------------------------------------------------ customer API

const phoneSchema = z.object({ phone: z.string().max(20) }).strict();

@Controller('v1/customer/auth')
export class CustomerAuthController {
  constructor(@Inject(CUSTOMERS) private readonly customers: CustomersService) {}

  @Post('otp')
  @HttpCode(202)
  start(@Body() body: unknown) {
    return this.customers.startOtp(phoneSchema.parse(body).phone);
  }

  @Post('verify')
  @HttpCode(200)
  verify(@Body() body: unknown) {
    const b = z
      .object({ phone: z.string().max(20), code: z.string().regex(/^\d{6}$/) })
      .strict()
      .parse(body);
    return this.customers.verifyOtp(b.phone, b.code);
  }
}

@Controller('v1/customer')
@UseGuards(CustomerGuard)
export class CustomerController {
  constructor(
    @Inject(CUSTOMERS) private readonly customers: CustomersService,
    @Inject(PAYMENTS) private readonly payments: PaymentsService,
    @Inject(IDEMPOTENCY) private readonly idem: IdempotencyStore,
  ) {}

  @Post('pin')
  @HttpCode(204)
  async setPin(@Req() req: AuthedRequest, @Body() body: unknown) {
    const b = z
      .object({ pin: z.string(), current_pin: z.string().optional() })
      .strict()
      .parse(body);
    await this.customers.setPin(req.customerId!, b.pin, b.current_pin);
  }

  @Post('linked-accounts/link')
  @HttpCode(200)
  async link(@Req() req: AuthedRequest, @Body() body: unknown) {
    const b = z
      .object({ national_id: z.string(), full_name: z.string().min(3).max(120) })
      .strict()
      .parse(body);
    return { object: 'list', data: await this.customers.linkPostAccounts(req.customerId!, b) };
  }

  @Get('linked-accounts')
  async accounts(@Req() req: AuthedRequest) {
    return { object: 'list', data: await this.customers.listAccounts(req.customerId!) };
  }

  @Post('linked-accounts/:id/default')
  @HttpCode(204)
  async setDefault(@Req() req: AuthedRequest, @Param('id') id: string) {
    await this.customers.setDefault(req.customerId!, uuid.parse(id));
  }

  @Get('approvals')
  async approvals(@Req() req: AuthedRequest) {
    const rows = await this.payments.pendingApprovals(req.customerId!);
    return {
      object: 'list',
      data: rows.map((p) => ({
        ...this.payments.view(p, 'customer'),
        merchant: { name: p.merchant_name, name_ar: p.merchant_name_ar },
      })),
    };
  }

  /** Look up a payment from a scanned QR code or a payment link before paying. */
  @Post('payments/lookup')
  @HttpCode(200)
  async lookup(@Req() req: AuthedRequest, @Body() body: unknown) {
    const b = z
      .object({
        qr: z.string().max(200).optional(),
        link_token: z.string().max(64).optional(),
        id: uuid.optional(),
      })
      .strict()
      .refine(
        (x) => [x.qr, x.link_token, x.id].filter(Boolean).length === 1,
        'give exactly one of qr, link_token, id',
      )
      .parse(body);
    const p = await this.payments.findForCustomer(req.customerId!, b);
    return {
      ...this.payments.view(p, 'customer'),
      merchant: { name: p.merchant_name, name_ar: p.merchant_name_ar },
    };
  }

  @Post('payments/:id/confirm')
  async confirm(
    @Req() req: AuthedRequest,
    @Param('id') id: string,
    @Body() body: unknown,
    @Res({ passthrough: true }) res: Response,
  ) {
    const pid = uuid.parse(id);
    const b = z
      .object({ account_id: uuid.optional(), pin: z.string().regex(/^\d{6}$/) })
      .strict()
      .parse(body);
    // the PIN is not part of the stored request fingerprint
    const out = await this.idem.run(
      `customer:${req.customerId}:confirm:${pid}`,
      req.header('idempotency-key'),
      { account_id: b.account_id ?? null },
      async () => {
        const p = await this.payments.confirm(req.customerId!, pid, b);
        return {
          status: p.status === 'unknown' ? 202 : 200,
          body: this.payments.view(p, 'customer'),
        };
      },
    );
    return sendStored(res, out);
  }
}

// ------------------------------------------------------------------ admin API

const merchantSchema = z
  .object({
    name: z.string().min(2).max(120),
    name_ar: z.string().max(120).optional(),
    category: z.enum(['restaurant', 'cafe', 'pharmacy', 'clothing', 'retail', 'other']),
    plan_id: z.string().max(40).optional(),
    payout_account_number: z
      .string()
      .regex(/^\d{8,20}$/)
      .optional(),
  })
  .strict();

const bp = z.number().int().min(0).max(10_000);
const optPiastres = z.number().int().min(0).nullable().optional();
const feeRuleSchema = z
  .object({
    name: z.string().min(3).max(120),
    scope: z
      .object({
        merchant_id: uuid.nullable().optional(),
        plan_id: z.string().nullable().optional(),
        merchant_category: z.string().nullable().optional(),
        method: z
          .enum(['qr', 'approval', 'link', 'otp', 'nfc', 'transfer', 'cash_collection'])
          .nullable()
          .optional(),
      })
      .strict()
      .default({}),
    min_amount: optPiastres,
    max_amount: optPiastres,
    swntq_fee: z
      .object({
        rate_bp: bp,
        fixed: z.number().int().min(0).default(0),
        min: optPiastres,
        max: optPiastres,
      })
      .strict(),
    swntq_fee_payer: z.enum(['merchant', 'customer', 'split']),
    customer_share_bp: bp.nullable().optional(),
    post_fee: z.discriminatedUnion('model', [
      z.object({ model: z.literal('none') }).strict(),
      z
        .object({
          model: z.literal('own_rate'),
          rate_bp: bp,
          min: optPiastres,
          max: optPiastres,
          tier_size: z.number().int().positive().nullable().optional(),
          paid_by: z.enum(['customer', 'swntq']),
        })
        .strict(),
      z.object({ model: z.literal('share_of_swntq_fee'), share_bp: bp }).strict(),
    ]),
    vat_rate_bp: bp,
    valid_from: z.coerce.date(),
    valid_to: z.coerce.date().nullable().optional(),
  })
  .strict();

@Controller('v1/admin')
@UseGuards(AdminGuard)
export class AdminController {
  constructor(
    @Inject(ADMIN) private readonly admin: AdminService,
    @Inject(OPERATIONS) private readonly ops: OperationsService,
    @Inject(PAYMENTS) private readonly payments: PaymentsService,
    @Inject(LEDGER) private readonly ledger: Ledger,
  ) {}

  @Post('merchants')
  createMerchant(@Body() body: unknown) {
    return this.admin.createMerchant(merchantSchema.parse(body) as NewMerchant);
  }

  @Get('fee-rules')
  async feeRules() {
    return { object: 'list', data: await this.admin.listFeeRules() };
  }

  /** Propose a new version of fee rule :id. A different admin must approve it. */
  @Post('fee-rules/:id/versions')
  proposeFeeRule(@Req() req: AuthedRequest, @Param('id') id: string, @Body() body: unknown) {
    const ruleId = z
      .string()
      .regex(/^[a-z0-9][a-z0-9_-]{1,40}$/)
      .parse(id);
    const b = feeRuleSchema.parse(body);
    const pf = b.post_fee;
    return this.admin.proposeFeeRule(req.adminName!, ruleId, {
      name: b.name,
      scope: {
        merchantId: b.scope.merchant_id ?? null,
        planId: b.scope.plan_id ?? null,
        merchantCategory: b.scope.merchant_category ?? null,
        method: b.scope.method ?? null,
      },
      minAmount: b.min_amount ?? null,
      maxAmount: b.max_amount ?? null,
      swntqFee: {
        rateBp: b.swntq_fee.rate_bp,
        fixed: b.swntq_fee.fixed,
        min: b.swntq_fee.min ?? null,
        max: b.swntq_fee.max ?? null,
      },
      swntqFeePayer: b.swntq_fee_payer,
      customerShareBp: b.customer_share_bp ?? null,
      postFee:
        pf.model === 'own_rate'
          ? {
              model: 'own_rate',
              rateBp: pf.rate_bp,
              min: pf.min ?? null,
              max: pf.max ?? null,
              tierSize: pf.tier_size ?? null,
              paidBy: pf.paid_by,
            }
          : pf.model === 'share_of_swntq_fee'
            ? { model: 'share_of_swntq_fee', shareBp: pf.share_bp }
            : { model: 'none' },
      vatRateBp: b.vat_rate_bp,
      validFrom: b.valid_from,
      validTo: b.valid_to ?? null,
    });
  }

  @Post('fee-rules/:id/versions/:version/approve')
  @HttpCode(200)
  approve(@Req() req: AuthedRequest, @Param('id') id: string, @Param('version') version: string) {
    return this.admin.approveFeeRule(
      req.adminName!,
      id,
      z.coerce.number().int().positive().parse(version),
    );
  }

  @Post('fee-rules/:id/versions/:version/reject')
  @HttpCode(200)
  reject(@Req() req: AuthedRequest, @Param('id') id: string, @Param('version') version: string) {
    return this.admin.rejectFeeRule(
      req.adminName!,
      id,
      z.coerce.number().int().positive().parse(version),
    );
  }

  @Post('payouts/run')
  @HttpCode(200)
  payouts(@Body() body: unknown) {
    return this.ops.runPayouts(z.object({ business_date: day }).strict().parse(body).business_date);
  }

  @Post('reconciliation/run')
  @HttpCode(200)
  reconcile(@Body() body: unknown) {
    return this.ops.runReconciliation(
      z.object({ business_date: day }).strict().parse(body).business_date,
    );
  }

  @Post('payments/resolve-unknown')
  @HttpCode(200)
  resolveUnknown() {
    return this.payments.resolveUnknown();
  }

  @Get('ledger/trial-balance')
  async trialBalance() {
    const balances = await this.ledger.trialBalance();
    const problems = await this.ledger.verify();
    return { object: 'list', data: balances, healthy: problems.length === 0, problems };
  }
}
