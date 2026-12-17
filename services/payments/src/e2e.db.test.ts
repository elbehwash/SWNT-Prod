/**
 * End-to-end: payments API -> post-adapter (JSON) -> Egypt Post XML client ->
 * simulator, on a real PostgreSQL. Runs the MVP loop: a merchant sells, the
 * customer pays from their Egypt Post account, the ledger books it, payouts and
 * daily reconciliation with Post run.
 */
import { randomBytes, randomUUID } from 'node:crypto';
import type { INestApplication } from '@nestjs/common';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';
import { HttpEgyptPostGateway, JsonEgyptPostGateway } from '@swntq/egypt-post';
import { businessDate } from '@swntq/ledger';
import { PostSimulator } from '@swntq/post-simulator';
import { createTestDatabase, type TestDatabase } from '../../../packages/db/src/testing.js';
import { createAdapterApp } from '../../post-adapter/src/app.js';
import { createApp } from './app.js';
import { loadConfig } from './config.js';

interface Stack {
  db: TestDatabase;
  sim: PostSimulator;
  adapter: INestApplication;
  app: INestApplication;
  url: string;
  clock: { offsetMs: number };
  close(): Promise<void>;
}

async function startStack(opts: {
  extensions: boolean;
  reverseFallback?: boolean;
}): Promise<Stack> {
  const db = await createTestDatabase();
  const sim = new PostSimulator({ hangMs: 600 });
  const simUrl = await sim.listen();
  const xml = new HttpEgyptPostGateway({
    baseUrl: simUrl,
    timeoutMs: 300,
    extensionsEnabled: opts.extensions,
    circuitBreaker: false,
  });
  const adapter = await createAdapterApp(xml, 'adapter-token-for-tests-1234');
  await adapter.listen(0, '127.0.0.1');
  const post = new JsonEgyptPostGateway({
    baseUrl: await adapter.getUrl(),
    token: 'adapter-token-for-tests-1234',
  });
  await post.refreshCapabilities();
  const clock = { offsetMs: 0 };
  const config = loadConfig({
    NODE_ENV: 'test',
    DATABASE_URL: db.url,
    POST_ADAPTER_URL: await adapter.getUrl(),
    DATA_KEY: randomBytes(32).toString('base64'),
    HASH_KEY: randomBytes(32).toString('base64'),
    JWT_SECRET: randomBytes(32).toString('hex'),
    ADMIN_KEYS: 'alice:admin-key-alice-0001,bob:admin-key-bob-0002',
    OTP_DEV_ECHO: 'true',
    RESOLVER_INTERVAL_MS: '0',
    UNKNOWN_RESOLVE_AFTER_SECONDS: '30',
    UNKNOWN_REVERSE_FALLBACK: opts.reverseFallback ? 'true' : 'false',
  });
  const app = await createApp({
    config,
    pool: db.pool,
    post,
    now: () => new Date(Date.now() + clock.offsetMs),
  });
  await app.listen(0, '127.0.0.1');
  const url = (await app.getUrl()).replace('[::1]', '127.0.0.1');
  return {
    db,
    sim,
    adapter,
    app,
    url,
    clock,
    async close() {
      await app.close();
      await adapter.close();
      await xml.close();
      await sim.close();
      await db.drop();
    },
  };
}

type Json = Record<string, any>;

function client(s: Stack) {
  const call = async (
    method: string,
    path: string,
    opts: { token?: string; body?: unknown; key?: string } = {},
  ) => {
    const res = await fetch(`${s.url}${path}`, {
      method,
      headers: {
        'content-type': 'application/json',
        ...(opts.token ? { authorization: `Bearer ${opts.token}` } : {}),
        ...(opts.key ? { 'idempotency-key': opts.key } : {}),
      },
      body: opts.body === undefined ? undefined : JSON.stringify(opts.body),
    });
    const text = await res.text();
    return {
      status: res.status,
      headers: res.headers,
      body: (text ? JSON.parse(text) : null) as Json,
    };
  };
  const admin = { alice: 'admin-key-alice-0001', bob: 'admin-key-bob-0002' };

  async function merchant(category = 'cafe') {
    const r = await call('POST', '/v1/admin/merchants', {
      token: admin.alice,
      body: {
        name: 'Cairo Coffee',
        name_ar: 'قهوة القاهرة',
        category,
        payout_account_number: `9999${Math.floor(Math.random() * 1e10)
          .toString()
          .padStart(10, '0')}`,
      },
    });
    expect(r.status).toBe(201);
    return r.body as { id: string; api_key: string };
  }

  async function customer(
    nid = `2900101${Math.floor(Math.random() * 1e7)
      .toString()
      .padStart(7, '0')}`,
    phone = `010${Math.floor(Math.random() * 1e8)
      .toString()
      .padStart(8, '0')}`,
  ) {
    const otp = await call('POST', '/v1/customer/auth/otp', { body: { phone } });
    expect(otp.status).toBe(202);
    const v = await call('POST', '/v1/customer/auth/verify', {
      body: { phone, code: otp.body.dev_code },
    });
    expect(v.status).toBe(200);
    const token = v.body.token as string;
    expect(
      (await call('POST', '/v1/customer/pin', { token, body: { pin: '482915' } })).status,
    ).toBe(204);
    const linked = await call('POST', '/v1/customer/linked-accounts/link', {
      token,
      body: { national_id: nid, full_name: 'عميل تجريبي' },
    });
    expect(linked.status).toBe(200);
    return { token, phone, nid, accounts: linked.body.data as Json[] };
  }

  async function pay(
    m: { api_key: string },
    c: { token: string },
    amount: number,
    method: 'qr' | 'link' | 'approval' = 'qr',
    extra: Json = {},
  ) {
    const created = await call('POST', '/v1/payments', {
      token: m.api_key,
      key: `create-${randomUUID()}`,
      body: { amount, method, reference: 'INV-1', ...extra },
    });
    expect(created.status).toBe(201);
    const confirm = await call('POST', `/v1/customer/payments/${created.body.id}/confirm`, {
      token: c.token,
      key: `confirm-${randomUUID()}`,
      body: { pin: '482915' },
    });
    return { created: created.body, confirm };
  }

  return { call, admin, merchant, customer, pay };
}

const today = () => businessDate(new Date());

// =============================================================================

describe('with the simulator (all Post operations available)', () => {
  let s: Stack;
  let api: ReturnType<typeof client>;
  beforeAll(async () => {
    s = await startStack({ extensions: true });
    api = client(s);
  });
  afterAll(async () => s?.close());
  beforeEach(() => {
    s.clock.offsetMs = 0;
  });

  it('runs the MVP loop: QR sale, customer pays from Egypt Post, ledger books it', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    expect(c.accounts.map((a) => [a.kind, a.eligible, a.is_default])).toEqual([
      ['current', true, true],
      ['savings', false, false],
    ]);

    const created = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: 'sale-0001-abc',
      body: { amount: 50000, method: 'qr', reference: 'R-42' },
    });
    expect(created.status).toBe(201);
    expect(created.body).toMatchObject({
      status: 'awaiting_payer',
      amount: 50000,
      customer_pays: 50600,
      merchant_receives: 49430,
    });
    expect(created.body.qr_payload).toMatch(/^SWNTQ1:/);

    const seen = await api.call('POST', '/v1/customer/payments/lookup', {
      token: c.token,
      body: { qr: created.body.qr_payload },
    });
    expect(seen.status).toBe(200);
    expect(seen.body).toMatchObject({
      id: created.body.id,
      customer_pays: 50600,
      merchant: { name_ar: 'قهوة القاهرة' },
    });
    expect(seen.body.merchant_receives).toBeUndefined();

    const paid = await api.call('POST', `/v1/customer/payments/${created.body.id}/confirm`, {
      token: c.token,
      key: 'confirm-0001-abc',
      body: { pin: '482915' },
    });
    expect(paid.status).toBe(200);
    expect(paid.body.status).toBe('succeeded');
    expect(paid.body.post_ref).toMatch(/^\d{19}$/);

    const trx = s.sim.transaction(created.body.id)!;
    expect(trx.amount).toBe(50600); // customer debited amount + Post's fee
    expect(trx.postFee).toBe(600);
    expect(s.sim.account(trx.acctNum)!.balance).toBe(1_000_000 - 50600);

    const tb = await api.call('GET', '/v1/admin/ledger/trial-balance', { token: api.admin.bob });
    expect(tb.body.healthy).toBe(true);
    const bal = Object.fromEntries((tb.body.data as Json[]).map((b) => [b.account, b.balance]));
    expect(bal[`merchant_payable:${m.id}`]).toBe(49430);
    expect(bal.vat_payable).toBe(70);
    expect(bal.swntq_fee_revenue).toBe(500);

    const events = await s.db.pool.query(
      `SELECT topic FROM payments.outbox WHERE key = $1 ORDER BY id`,
      [created.body.id],
    );
    expect(events.rows.map((r) => r.topic)).toEqual(['payment.created', 'payment.succeeded']);
  });

  it('idempotency: replays return the first result; a changed body is refused; Post is called once', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const key = `k-${randomUUID()}`;
    const a = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key,
      body: { amount: 12345, method: 'qr' },
    });
    const b = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key,
      body: { amount: 12345, method: 'qr' },
    });
    expect(b.body.id).toBe(a.body.id);
    expect(b.headers.get('idempotent-replayed')).toBe('true');
    const conflict = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key,
      body: { amount: 99999, method: 'qr' },
    });
    expect(conflict.status).toBe(409);
    expect(conflict.body.code).toBe('idempotency_conflict');
    expect(
      (
        await api.call('POST', '/v1/payments', {
          token: m.api_key,
          body: { amount: 1, method: 'qr' },
        })
      ).body.code,
    ).toBe('idempotency_key_required');

    const ck = `c-${randomUUID()}`;
    const calls = () => s.sim.calls.filter((x) => x.path.endsWith('/payment/execute')).length;
    const before = calls();
    const [p1, p2] = await Promise.all([
      api.call('POST', `/v1/customer/payments/${a.body.id}/confirm`, {
        token: c.token,
        key: ck,
        body: { pin: '482915' },
      }),
      api.call('POST', `/v1/customer/payments/${a.body.id}/confirm`, {
        token: c.token,
        key: ck,
        body: { pin: '482915' },
      }),
    ]);
    const statuses = [p1.status, p2.status].sort();
    expect(statuses[0]).toBe(200);
    expect([200, 409]).toContain(statuses[1]); // the replay, or "still in progress"
    const p3 = await api.call('POST', `/v1/customer/payments/${a.body.id}/confirm`, {
      token: c.token,
      key: ck,
      body: { pin: '482915' },
    });
    expect(p3.body.status).toBe('succeeded');
    expect(p3.headers.get('idempotent-replayed')).toBe('true');
    expect(calls() - before).toBe(1);

    const again = await api.call('POST', `/v1/customer/payments/${a.body.id}/confirm`, {
      token: c.token,
      key: `other-${randomUUID()}`,
      body: { pin: '482915' },
    });
    expect(again.status).toBe(409);
    expect(again.body.code).toBe('invalid_state');
  });

  it('a Post rejection fails the payment and books nothing', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const { created, confirm } = await api.pay(m, c, 10051); // simulator: insufficient balance
    expect(confirm.body).toMatchObject({
      status: 'failed',
      failure: { code: 'insufficient_balance' },
    });
    const entries = await s.db.pool.query('SELECT 1 FROM ledger.entries WHERE payment_id = $1', [
      created.id,
    ]);
    expect(entries.rowCount).toBe(0);
  });

  it('wrong PIN, missing PIN set-up and ineligible accounts are refused', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const p = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 5000, method: 'qr' },
    });
    const bad = await api.call('POST', `/v1/customer/payments/${p.body.id}/confirm`, {
      token: c.token,
      key: `k-${randomUUID()}`,
      body: { pin: '000001' },
    });
    expect(bad.status).toBe(401);
    expect(bad.body.code).toBe('pin_invalid');
    expect(bad.body.title_ar).toBeTruthy();
    const savings = c.accounts.find((a) => a.kind === 'savings')!;
    const inel = await api.call('POST', `/v1/customer/payments/${p.body.id}/confirm`, {
      token: c.token,
      key: `k-${randomUUID()}`,
      body: { pin: '482915', account_id: savings.id },
    });
    expect(inel.body.code).toBe('account_not_eligible');
  });

  it('approval payments are visible and payable only by the named customer', async () => {
    const m = await api.merchant('pharmacy');
    const c = await api.customer();
    const other = await api.customer();
    const p = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 7500, method: 'approval', customer_phone: c.phone },
    });
    expect(p.status).toBe(201);
    const mine = await api.call('GET', '/v1/customer/approvals', { token: c.token });
    expect(mine.body.data.map((x: Json) => x.id)).toContain(p.body.id);
    const theirs = await api.call('GET', '/v1/customer/approvals', { token: other.token });
    expect(theirs.body.data).toHaveLength(0);
    const steal = await api.call('POST', `/v1/customer/payments/${p.body.id}/confirm`, {
      token: other.token,
      key: `k-${randomUUID()}`,
      body: { pin: '482915' },
    });
    expect(steal.status).toBe(404);
    const ok = await api.call('POST', `/v1/customer/payments/${p.body.id}/confirm`, {
      token: c.token,
      key: `k-${randomUUID()}`,
      body: { pin: '482915' },
    });
    expect(ok.body.status).toBe('succeeded');
  });

  it('payment links resolve by token', async () => {
    const m = await api.merchant('clothing');
    const c = await api.customer();
    const p = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 150000, method: 'link', description: 'Jacket' },
    });
    expect(p.body.payment_url).toMatch(/^https:\/\/pay\.swntq\.com\/l\/[A-Za-z0-9_-]+$/);
    const token = p.body.payment_url.split('/').pop();
    const seen = await api.call('POST', '/v1/customer/payments/lookup', {
      token: c.token,
      body: { link_token: token },
    });
    expect(seen.body).toMatchObject({ id: p.body.id, method: 'link', description: 'Jacket' });
  });

  it('a forged QR is refused', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const p = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 5000, method: 'qr' },
    });
    const forged = p.body.qr_payload.slice(0, -4) + 'AAAA';
    expect(
      (
        await api.call('POST', '/v1/customer/payments/lookup', {
          token: c.token,
          body: { qr: forged },
        })
      ).status,
    ).toBe(404);
  });

  it('a timeout leaves the payment unknown; status inquiry resolves it without a second debit', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const { created, confirm } = await api.pay(m, c, 10013); // Post debits, reply too late
    expect(confirm.status).toBe(202);
    expect(confirm.body.status).toBe('unknown');

    // too early: resolver waits for Post's own processing timeout
    expect(
      (await api.call('POST', '/v1/admin/payments/resolve-unknown', { token: api.admin.alice }))
        .body.resolved,
    ).toBe(0);
    s.clock.offsetMs = 60_000;
    expect(
      (await api.call('POST', '/v1/admin/payments/resolve-unknown', { token: api.admin.alice }))
        .body.resolved,
    ).toBe(1);
    const p = await api.call('GET', `/v1/payments/${created.id}`, { token: m.api_key });
    expect(p.body.status).toBe('succeeded');
    expect(s.sim.calls.filter((x) => x.path.endsWith('/payment/execute')).length).toBeGreaterThan(
      0,
    );
    expect(s.sim.transaction(created.id)!.state).toBe('D');
    const executes = await s.db.pool.query(
      `SELECT count(*)::int AS n FROM payments.payment_attempts WHERE payment_id = $1 AND step = 'execute'`,
      [created.id],
    );
    expect(executes.rows[0].n).toBe(1);
  });

  it('a timeout where Post did nothing resolves to failed', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const { created, confirm } = await api.pay(m, c, 10014);
    expect(confirm.body.status).toBe('unknown');
    s.clock.offsetMs = 60_000;
    await api.call('POST', '/v1/admin/payments/resolve-unknown', { token: api.admin.alice });
    const p = await api.call('GET', `/v1/payments/${created.id}`, { token: m.api_key });
    expect(p.body).toMatchObject({ status: 'failed', failure: { code: 'not_processed_by_post' } });
  });

  it('refund reverses at Post and books the mirror entry', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const { created, confirm } = await api.pay(m, c, 25000);
    expect(confirm.body.status).toBe('succeeded');
    const acct = s.sim.transaction(created.id)!.acctNum;
    const before = s.sim.account(acct)!.balance;
    const r = await api.call('POST', `/v1/payments/${created.id}/refund`, {
      token: m.api_key,
      key: `rf-${randomUUID()}`,
      body: {},
    });
    expect(r.status).toBe(200);
    expect(r.body.status).toBe('refunded');
    expect(s.sim.account(acct)!.balance - before).toBe(25600);
    const entries = await s.db.pool.query(
      'SELECT kind FROM ledger.entries WHERE payment_id = $1 ORDER BY created_at',
      [created.id],
    );
    expect(entries.rows.map((e) => e.kind)).toEqual(['payment.captured', 'payment.reversed']);
    const tb = await api.call('GET', '/v1/admin/ledger/trial-balance', { token: api.admin.alice });
    const bal = Object.fromEntries((tb.body.data as Json[]).map((b) => [b.account, b.balance]));
    expect(bal[`merchant_payable:${m.id}`]).toBe(0);
  });

  it('expired payments cannot be paid', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const p = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 5000, method: 'qr' },
    });
    s.clock.offsetMs = 301_000;
    const r = await api.call('POST', `/v1/customer/payments/${p.body.id}/confirm`, {
      token: c.token,
      key: `k-${randomUUID()}`,
      body: { pin: '482915' },
    });
    expect(r.status).toBe(410);
    expect(
      (await api.call('GET', `/v1/payments/${p.body.id}`, { token: m.api_key })).body.status,
    ).toBe('expired');
  });

  it('limits: a payment above the per-payment limit is refused at creation', async () => {
    const m = await api.merchant();
    const r = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 2_000_000, method: 'qr' },
    });
    expect(r.status).toBe(422);
    expect(r.body.code).toBe('limit_exceeded');
  });

  it('fee changes need a second person and never change past payments', async () => {
    const m = await api.merchant('restaurant');
    const before = await api.call('GET', '/v1/fees/quote?amount=500&method=qr', {
      token: m.api_key,
    });
    expect(before.body).toMatchObject({
      customer_pays: 50600,
      merchant_receives: 49430,
      rule: 'default@1',
    });
    const old = await api.call('POST', '/v1/payments', {
      token: m.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 50000, method: 'qr' },
    });

    const proposal = {
      name: 'Restaurants: 70/30 share with Post',
      scope: { merchant_category: 'restaurant' },
      swntq_fee: { rate_bp: 100, fixed: 0 },
      swntq_fee_payer: 'merchant',
      post_fee: { model: 'share_of_swntq_fee', share_bp: 3000 },
      vat_rate_bp: 1400,
      valid_from: new Date(Date.now() - 1000).toISOString(),
    };
    const v = await api.call('POST', '/v1/admin/fee-rules/restaurants/versions', {
      token: api.admin.alice,
      body: proposal,
    });
    expect(v.status).toBe(201);
    expect(v.body).toMatchObject({ id: 'restaurants', version: 1, status: 'pending_approval' });
    // not active until approved
    expect(
      (await api.call('GET', '/v1/fees/quote?amount=500&method=qr', { token: m.api_key })).body
        .rule,
    ).toBe('default@1');
    const self = await api.call('POST', '/v1/admin/fee-rules/restaurants/versions/1/approve', {
      token: api.admin.alice,
    });
    expect(self.status).toBe(409);
    expect(self.body.code).toBe('approval_required');
    expect(
      (
        await api.call('POST', '/v1/admin/fee-rules/restaurants/versions/1/approve', {
          token: api.admin.bob,
        })
      ).status,
    ).toBe(200);

    const after = await api.call('GET', '/v1/fees/quote?amount=500&method=qr', {
      token: m.api_key,
    });
    expect(after.body).toMatchObject({
      customer_pays: 50000,
      merchant_receives: 49430,
      post_fee: 150,
      rule: 'restaurants@1',
    });
    const oldNow = await api.call('GET', `/v1/payments/${old.body.id}`, { token: m.api_key });
    expect(oldNow.body.fees.rule).toBe('default@1');
    expect(oldNow.body.customer_pays).toBe(50600);

    const bad = await api.call('POST', '/v1/admin/fee-rules/x1/versions', {
      token: api.admin.alice,
      body: { ...proposal, swntq_fee: { rate_bp: 20000, fixed: 0 } },
    });
    expect(bad.status).toBe(400);
  });

  it('daily payouts and reconciliation with Egypt Post balance to the piastre', async () => {
    // isolate: earlier tests left their own movements on today's statement too
    const m = await api.merchant('retail');
    const c = await api.customer();
    await api.pay(m, c, 30000);
    await api.pay(m, c, 45025);
    const payouts = await api.call('POST', '/v1/admin/payouts/run', {
      token: api.admin.alice,
      body: { business_date: today() },
    });
    expect(payouts.status).toBe(200);
    const mine = (payouts.body.payouts as Json[]).find((p) => p.merchant_id === m.id)!;
    expect(mine).toMatchObject({ status: 'paid', payment_count: 2 });
    // running again pays nothing twice
    const again = await api.call('POST', '/v1/admin/payouts/run', {
      token: api.admin.alice,
      body: { business_date: today() },
    });
    expect((again.body.payouts as Json[]).find((p) => p.merchant_id === m.id)).toBeUndefined();

    const recon = await api.call('POST', '/v1/admin/reconciliation/run', {
      token: api.admin.bob,
      body: { business_date: today() },
    });
    expect(recon.status).toBe(200);
    // the unknown-then-resolved and refunded payments above are on both sides as well
    const unexpected = (recon.body.exceptions as Json[]).filter(
      (e) => !e.linked_to_unknown_payment,
    );
    expect(unexpected).toEqual([]);
    expect(recon.body.summary.swntqNet).toBe(recon.body.summary.postNet);

    const tb = await api.call('GET', '/v1/admin/ledger/trial-balance', { token: api.admin.alice });
    expect(tb.body.healthy).toBe(true);
    const bal = Object.fromEntries((tb.body.data as Json[]).map((b) => [b.account, b.balance]));
    expect(bal[`merchant_payable:${m.id}`]).toBe(0);
  });

  it('reconciliation flags a Post debit that Swntq has not booked', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const { created, confirm } = await api.pay(m, c, 20013); // Post debits, Swntq times out
    expect(confirm.body.status).toBe('unknown');
    await new Promise((r) => setTimeout(r, 700)); // let the late reply land at the simulator
    const recon = await api.call('POST', '/v1/admin/reconciliation/run', {
      token: api.admin.bob,
      body: { business_date: today() },
    });
    expect(recon.body.status).toBe('exceptions');
    const ex = (recon.body.exceptions as Json[]).find((e) => e.trxId === created.id);
    expect(ex).toMatchObject({ result: 'missing_at_swntq', linked_to_unknown_payment: true });
  });

  it('auth: errors are problem details in English and Arabic', async () => {
    const r = await api.call('GET', '/v1/payments');
    expect(r.status).toBe(401);
    expect(r.headers.get('content-type')).toContain('application/problem+json');
    expect(r.body).toMatchObject({
      code: 'unauthorized',
      title: 'Authentication required',
      title_ar: 'يلزم تسجيل الدخول',
    });
    expect((await api.call('GET', '/v1/admin/fee-rules', { token: 'sk_live_wrong' })).status).toBe(
      401,
    );
  });

  it('merchants only see their own payments', async () => {
    const a = await api.merchant();
    const b = await api.merchant();
    const p = await api.call('POST', '/v1/payments', {
      token: a.api_key,
      key: `k-${randomUUID()}`,
      body: { amount: 5000, method: 'qr' },
    });
    expect((await api.call('GET', `/v1/payments/${p.body.id}`, { token: b.api_key })).status).toBe(
      404,
    );
    const list = await api.call('GET', '/v1/payments?limit=1', { token: a.api_key });
    expect(list.body.data).toHaveLength(1);
  });

  it('linked accounts show the Post balance when Post offers a balance inquiry', async () => {
    const c = await api.customer();
    const r = await api.call('GET', '/v1/customer/linked-accounts', { token: c.token });
    const current = (r.body.data as Json[]).find((a) => a.kind === 'current')!;
    expect(current).toMatchObject({ balance: 1_000_000, balance_status: 'available' });
    expect(current.last4).toHaveLength(4);
    // full account numbers are never returned or stored in clear
    expect(JSON.stringify(r.body)).not.toMatch(/\d{10,}/);
    const raw = await s.db.pool.query(
      'SELECT account_number_enc FROM payments.linked_accounts LIMIT 1',
    );
    expect(raw.rows[0].account_number_enc).toMatch(/^v1\./);
  });
});

// =============================================================================

describe('against real Egypt Post today (only register, execute and reverse)', () => {
  let s: Stack;
  let api: ReturnType<typeof client>;
  beforeAll(async () => {
    s = await startStack({ extensions: false, reverseFallback: true });
    api = client(s);
  });
  afterAll(async () => s?.close());

  it('reports the pending operations as unavailable', async () => {
    const r = await api.call('GET', '/readyz');
    expect(r.body.egypt_post_operations).toMatchObject({
      register: true,
      execute: true,
      reverse: true,
      statusInquiry: false,
      statement: false,
    });
    const recon = await api.call('POST', '/v1/admin/reconciliation/run', {
      token: api.admin.alice,
      body: { business_date: today() },
    });
    expect(recon.status).toBe(501);
    expect(recon.body.code).toBe('post_operation_unavailable');
    const c = await api.customer();
    const acc = await api.call('GET', '/v1/customer/linked-accounts', { token: c.token });
    expect(acc.body.data[0]).toMatchObject({
      balance: null,
      balance_status: 'not_offered_by_post',
    });
  });

  it('resolves an unknown payment with the agreed reversal fallback: never charged twice', async () => {
    const m = await api.merchant();
    const c = await api.customer();
    const { created, confirm } = await api.pay(m, c, 10013); // Post debits; reply too late
    expect(confirm.body.status).toBe('unknown');
    await new Promise((r) => setTimeout(r, 700));
    s.clock.offsetMs = 60_000;
    await api.call('POST', '/v1/admin/payments/resolve-unknown', { token: api.admin.alice });
    const p = await api.call('GET', `/v1/payments/${created.id}`, { token: m.api_key });
    expect(p.body).toMatchObject({ status: 'failed', failure: { code: 'reversed_after_timeout' } });
    const t = s.sim.transaction(created.id)!;
    expect(t.state).toBe('R');
    expect(s.sim.account(t.acctNum)!.balance).toBe(1_000_000); // the customer got the money back
  });
});
