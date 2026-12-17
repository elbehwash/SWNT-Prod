import { randomUUID } from 'node:crypto';
import fc from 'fast-check';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { withTransaction } from '@swntq/db';
import { createTestDatabase, type TestDatabase } from '../../db/src/testing.js';
import {
  ACCOUNTS,
  capturedPaymentLines,
  Ledger,
  LedgerError,
  merchantPayable,
  merchantPayoutLines,
  postFeeSettlementLines,
  revenueSweepLines,
  type EntryInput,
} from './index.js';

let db: TestDatabase;
let ledger: Ledger;

beforeAll(async () => {
  db = await createTestDatabase();
  ledger = new Ledger(db.pool);
  await ledger.init();
});
afterAll(async () => db?.drop());

const DAY = '2027-03-01';
const key = () => `test:${randomUUID()}`;

function simple(amount = 1000, k = key()): EntryInput {
  return {
    idempotencyKey: k,
    kind: 'test',
    effectiveDate: DAY,
    lines: [
      { account: ACCOUNTS.transit, direction: 'debit', amount },
      { account: ACCOUNTS.suspense, direction: 'credit', amount },
    ],
  };
}

describe('posting rules', () => {
  it('posts a balanced entry and updates balances', async () => {
    const before = await ledger.balance(ACCOUNTS.transit);
    const e = await ledger.post(simple(1234));
    expect(e.created).toBe(true);
    const after = await ledger.balance(ACCOUNTS.transit);
    expect(after.balance - before.balance).toBe(1234);
  });

  it('rejects an unbalanced entry before touching the database', async () => {
    const bad = simple();
    bad.lines[1]!.amount = 999;
    await expect(ledger.post(bad)).rejects.toMatchObject({ code: 'unbalanced' });
  });

  it.each([
    ['zero amount', 0],
    ['negative amount', -5],
    ['fractional amount', 1.5],
  ])('rejects a %s', async (_l, amount) => {
    const bad = simple();
    bad.lines[0]!.amount = amount;
    bad.lines[1]!.amount = amount;
    await expect(ledger.post(bad)).rejects.toBeInstanceOf(LedgerError);
  });

  it('rejects a single-line entry and unknown accounts', async () => {
    await expect(ledger.post({ ...simple(), lines: [simple().lines[0]!] })).rejects.toMatchObject({
      code: 'invalid_posting',
    });
    const bad = simple();
    bad.lines[1]!.account = 'petty_cash';
    await expect(ledger.post(bad)).rejects.toMatchObject({ code: 'unknown_account' });
  });

  it('the database itself refuses an unbalanced entry at commit', async () => {
    await expect(
      withTransaction(db.pool, async (c) => {
        const acct = await c.query<{ id: number }>(
          `SELECT id FROM ledger.accounts WHERE code = 'transit'`,
        );
        const e = await c.query<{ id: string }>(
          `INSERT INTO ledger.entries (idempotency_key, request_hash, kind, effective_date)
           VALUES ($1, 'x', 'raw', $2) RETURNING id`,
          [key(), DAY],
        );
        await c.query(
          `INSERT INTO ledger.postings (entry_id, account_id, direction, amount) VALUES ($1, $2, 'D', 100)`,
          [e.rows[0]!.id, acct.rows[0]!.id],
        );
        await c.query(
          `INSERT INTO ledger.postings (entry_id, account_id, direction, amount) VALUES ($1, $2, 'C', 99)`,
          [e.rows[0]!.id, acct.rows[0]!.id],
        );
      }),
    ).rejects.toThrow(/unbalanced/);
  });

  it('the database refuses an entry without postings', async () => {
    await expect(
      db.pool.query(
        `INSERT INTO ledger.entries (idempotency_key, request_hash, kind, effective_date)
         VALUES ($1, 'x', 'raw', $2)`,
        [key(), DAY],
      ),
    ).rejects.toThrow(/no postings/);
  });
});

describe('append-only', () => {
  it('refuses UPDATE, DELETE and TRUNCATE on entries and postings', async () => {
    const e = await ledger.post(simple());
    await expect(
      db.pool.query(`UPDATE ledger.entries SET memo = 'x' WHERE id = $1`, [e.id]),
    ).rejects.toThrow(/append-only/);
    await expect(db.pool.query(`DELETE FROM ledger.entries WHERE id = $1`, [e.id])).rejects.toThrow(
      /append-only/,
    );
    await expect(
      db.pool.query(`UPDATE ledger.postings SET amount = 1 WHERE entry_id = $1`, [e.id]),
    ).rejects.toThrow(/append-only/);
    await expect(
      db.pool.query(`DELETE FROM ledger.postings WHERE entry_id = $1`, [e.id]),
    ).rejects.toThrow(/append-only/);
    await expect(db.pool.query(`TRUNCATE ledger.postings CASCADE`)).rejects.toThrow(/append-only/);
  });
});

describe('idempotency', () => {
  it('same key and content returns the original entry once', async () => {
    const input = simple(500);
    const before = await ledger.balance(ACCOUNTS.transit);
    const a = await ledger.post(input);
    const b = await ledger.post(input);
    expect(b.id).toBe(a.id);
    expect(b.created).toBe(false);
    expect((await ledger.balance(ACCOUNTS.transit)).balance - before.balance).toBe(500);
  });

  it('same key with different content is a conflict', async () => {
    const k = key();
    await ledger.post(simple(500, k));
    await expect(ledger.post(simple(501, k))).rejects.toMatchObject({
      code: 'idempotency_conflict',
    });
  });

  it('concurrent identical posts create exactly one entry', async () => {
    const input = simple(777);
    const before = await ledger.balance(ACCOUNTS.transit);
    const results = await Promise.all(Array.from({ length: 10 }, () => ledger.post(input)));
    expect(new Set(results.map((r) => r.id)).size).toBe(1);
    expect(results.filter((r) => r.created)).toHaveLength(1);
    expect((await ledger.balance(ACCOUNTS.transit)).balance - before.balance).toBe(777);
  });
});

describe('reversal', () => {
  it('posts the mirror image once and nets to zero', async () => {
    const merchant = randomUUID();
    const original = await ledger.post({
      idempotencyKey: key(),
      kind: 'payment.captured',
      effectiveDate: DAY,
      paymentId: randomUUID(),
      postRef: 'REF-1',
      lines: capturedPaymentLines(
        merchant,
        { customerPays: 50600, merchantReceives: 49430, postFee: 600, swntqNet: 500, vat: 70 },
        { postFeeDeductedAtSource: false },
      ),
    });
    const rev = await ledger.reverse(original.id, {
      idempotencyKey: key(),
      kind: 'payment.reversed',
      effectiveDate: DAY,
    });
    expect(rev.reversesEntryId).toBe(original.id);
    expect(rev.paymentId).toBe(original.paymentId);
    expect((await ledger.balance(merchantPayable(merchant))).balance).toBe(0);
    await expect(
      ledger.reverse(original.id, {
        idempotencyKey: key(),
        kind: 'payment.reversed',
        effectiveDate: DAY,
      }),
    ).rejects.toMatchObject({ code: 'already_reversed' });
    const entries = await ledger.entriesForPayment(original.paymentId!);
    expect(entries.map((e) => e.kind)).toEqual(['payment.captured', 'payment.reversed']);
  });

  it('a reversal retried with the same key is idempotent', async () => {
    const original = await ledger.post(simple(300));
    const k = key();
    const a = await ledger.reverse(original.id, {
      idempotencyKey: k,
      kind: 'r',
      effectiveDate: DAY,
    });
    const b = await ledger.reverse(original.id, {
      idempotencyKey: k,
      kind: 'r',
      effectiveDate: DAY,
    });
    expect(b.id).toBe(a.id);
    expect(b.created).toBe(false);
  });
});

describe('Phase 3 worked example: EGP 500 QR payment, 1% fee, 14% VAT, 70/30 share', () => {
  it('leaves merchant payable and transit at zero after payout, Post settlement and sweep', async () => {
    const merchant = randomUUID();
    const before = await ledger.balance(ACCOUNTS.transit);
    const paymentId = randomUUID();
    const figures = {
      customerPays: 50000,
      merchantReceives: 49430,
      postFee: 150,
      swntqNet: 350,
      vat: 70,
    };
    await ledger.post({
      idempotencyKey: key(),
      kind: 'payment.captured',
      effectiveDate: DAY,
      paymentId,
      lines: capturedPaymentLines(merchant, figures, { postFeeDeductedAtSource: false }),
    });
    expect((await ledger.balance(merchantPayable(merchant))).balance).toBe(49430);
    await ledger.post({
      idempotencyKey: key(),
      kind: 'payout',
      effectiveDate: DAY,
      lines: merchantPayoutLines(merchant, 49430),
    });
    await ledger.post({
      idempotencyKey: key(),
      kind: 'post_fee.settled',
      effectiveDate: DAY,
      lines: postFeeSettlementLines(150),
    });
    await ledger.post({
      idempotencyKey: key(),
      kind: 'revenue.swept',
      effectiveDate: DAY,
      lines: revenueSweepLines(420),
    });
    expect((await ledger.balance(merchantPayable(merchant))).balance).toBe(0);
    expect((await ledger.balance(ACCOUNTS.transit)).balance).toBe(before.balance);
  });

  it('negative Swntq net (Post minimum above the fee) books as a debit to revenue', () => {
    const lines = capturedPaymentLines(
      randomUUID(),
      { customerPays: 50000, merchantReceives: 49430, postFee: 600, swntqNet: -100, vat: 70 },
      { postFeeDeductedAtSource: false },
    );
    expect(lines).toContainEqual({
      account: ACCOUNTS.swntqFeeRevenue,
      direction: 'debit',
      amount: 100,
    });
  });

  it('Post fee deducted at source is settled inside the same entry', () => {
    const lines = capturedPaymentLines(
      randomUUID(),
      { customerPays: 50600, merchantReceives: 49430, postFee: 600, swntqNet: 500, vat: 70 },
      { postFeeDeductedAtSource: true },
    );
    const transit = lines.filter((l) => l.account === ACCOUNTS.transit);
    const net = transit.reduce((s, l) => s + (l.direction === 'debit' ? l.amount : -l.amount), 0);
    expect(net).toBe(50000);
  });

  it('refuses figures that do not add up', () => {
    expect(() =>
      capturedPaymentLines(
        randomUUID(),
        { customerPays: 50000, merchantReceives: 49430, postFee: 150, swntqNet: 350, vat: 71 },
        { postFeeDeductedAtSource: false },
      ),
    ).toThrow();
  });
});

describe('ledger-wide invariants', () => {
  it('random concurrent payments keep the ledger balanced and totals consistent', async () => {
    const merchants = Array.from({ length: 3 }, () => randomUUID());
    await fc.assert(
      fc.asyncProperty(
        fc.array(
          fc.record({
            m: fc.integer({ min: 0, max: 2 }),
            amount: fc.integer({ min: 100, max: 10_000_000 }),
            fee: fc.integer({ min: 0, max: 99 }),
          }),
          { minLength: 1, maxLength: 15 },
        ),
        async (payments) => {
          await Promise.all(
            payments.map((p) => {
              const fee = Math.floor((p.amount * p.fee) / 10_000);
              return ledger.post({
                idempotencyKey: key(),
                kind: 'payment.captured',
                effectiveDate: DAY,
                lines: capturedPaymentLines(
                  merchants[p.m]!,
                  {
                    customerPays: p.amount,
                    merchantReceives: p.amount - fee,
                    postFee: 0,
                    swntqNet: fee,
                    vat: 0,
                  },
                  { postFeeDeductedAtSource: false },
                ),
              });
            }),
          );
        },
      ),
      { numRuns: 15 },
    );
    expect(await ledger.verify()).toEqual([]);
    const tb = await ledger.trialBalance();
    const d = tb.reduce((s, b) => s + b.debits, 0);
    const c = tb.reduce((s, b) => s + b.credits, 0);
    expect(d).toBe(c);
  });
});
