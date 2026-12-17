/**
 * Double-entry, append-only ledger. One entry = two or more postings whose
 * debits equal their credits. The database enforces balance (deferred
 * constraint trigger) and immutability (triggers refuse UPDATE/DELETE/TRUNCATE);
 * this module validates the same rules first so callers get clear errors.
 *
 * post() runs inside the caller's transaction, so a payment's state change, its
 * ledger entry and its outbox event commit together or not at all.
 */
import { createHash } from 'node:crypto';
import type { Pool, PoolClient, Queryable } from '@swntq/db';
import { withTransaction } from '@swntq/db';
import { assertPositive, type Piastres } from '@swntq/money';

export * from './accounts.js';
export * from './templates.js';
export * from './business-date.js';

import { SYSTEM_ACCOUNTS, accountSpec, type AccountType } from './accounts.js';

export type Direction = 'debit' | 'credit';

export interface PostingInput {
  account: string; // account code
  direction: Direction;
  amount: Piastres;
}

export interface EntryInput {
  idempotencyKey: string;
  kind: string;
  effectiveDate: string; // YYYY-MM-DD
  paymentId?: string | null;
  postRef?: string | null;
  memo?: string | null;
  metadata?: Record<string, unknown>;
  lines: PostingInput[];
}

export interface Entry {
  id: string;
  idempotencyKey: string;
  kind: string;
  effectiveDate: string;
  paymentId: string | null;
  postRef: string | null;
  reversesEntryId: string | null;
  memo: string | null;
  createdAt: Date;
  lines: PostingInput[];
  /** false when an earlier call with the same idempotency key already posted it */
  created: boolean;
}

export interface Balance {
  account: string;
  type: AccountType;
  debits: Piastres;
  credits: Piastres;
  /** Signed on the account's normal side: debit-normal for assets and expenses. */
  balance: Piastres;
}

export class LedgerError extends Error {
  override name = 'LedgerError';
  constructor(
    public readonly code:
      | 'unbalanced'
      | 'invalid_posting'
      | 'unknown_account'
      | 'idempotency_conflict'
      | 'already_reversed'
      | 'not_found',
    message: string,
  ) {
    super(message);
  }
}

const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

/** Validate an entry before it reaches the database. */
export function validateEntry(input: EntryInput): void {
  if (!input.idempotencyKey) throw new LedgerError('invalid_posting', 'idempotencyKey is required');
  if (!DATE_RE.test(input.effectiveDate))
    throw new LedgerError('invalid_posting', `effectiveDate must be YYYY-MM-DD`);
  if (input.lines.length < 2)
    throw new LedgerError('invalid_posting', 'an entry needs at least two postings');
  let debits = 0;
  let credits = 0;
  for (const line of input.lines) {
    try {
      assertPositive(line.amount, `posting on ${line.account}`);
    } catch (e) {
      throw new LedgerError('invalid_posting', (e as Error).message);
    }
    if (line.direction === 'debit') debits += line.amount;
    else if (line.direction === 'credit') credits += line.amount;
    else throw new LedgerError('invalid_posting', `bad direction ${String(line.direction)}`);
  }
  if (debits !== credits) {
    throw new LedgerError('unbalanced', `debits ${debits} do not equal credits ${credits}`);
  }
}

function requestHash(input: EntryInput, reversesEntryId: string | null): string {
  const canonical = JSON.stringify({
    kind: input.kind,
    effectiveDate: input.effectiveDate,
    paymentId: input.paymentId ?? null,
    postRef: input.postRef ?? null,
    reversesEntryId,
    lines: [...input.lines]
      .map((l) => [l.account, l.direction, l.amount])
      .sort((a, b) => JSON.stringify(a).localeCompare(JSON.stringify(b))),
  });
  return createHash('sha256').update(canonical).digest('hex');
}

type Executor = Pool | PoolClient;

function isPool(x: Executor): x is Pool {
  return typeof (x as Pool).connect === 'function' && !(x as PoolClient).release;
}

export class Ledger {
  constructor(private readonly pool: Pool) {}

  private async run<T>(executor: Executor | undefined, fn: (c: PoolClient) => Promise<T>) {
    const ex = executor ?? this.pool;
    if (isPool(ex)) return withTransaction(ex, fn);
    return fn(ex);
  }

  /** Create the system accounts (idempotent). */
  async init(executor?: Executor): Promise<void> {
    await this.run(executor, async (c) => {
      for (const spec of SYSTEM_ACCOUNTS)
        await ensureAccount(c, spec.code, spec.name, spec.type, null);
    });
  }

  /**
   * Post a balanced entry. Same idempotency key + same content returns the
   * original entry; same key with different content is a conflict.
   */
  async post(input: EntryInput, executor?: Executor): Promise<Entry> {
    validateEntry(input);
    return this.run(executor, (c) => this.insertEntry(c, input, null));
  }

  /** Post the mirror image of an entry, linked to it. An entry can be reversed once. */
  async reverse(
    entryId: string,
    opts: { idempotencyKey: string; kind: string; effectiveDate: string; memo?: string },
    executor?: Executor,
  ): Promise<Entry> {
    return this.run(executor, async (c) => {
      const original = await this.getEntry(entryId, c);
      if (!original) throw new LedgerError('not_found', `entry ${entryId} not found`);
      const input: EntryInput = {
        idempotencyKey: opts.idempotencyKey,
        kind: opts.kind,
        effectiveDate: opts.effectiveDate,
        paymentId: original.paymentId,
        postRef: original.postRef,
        memo: opts.memo ?? `reversal of ${entryId}`,
        lines: original.lines.map((l) => ({
          account: l.account,
          amount: l.amount,
          direction: l.direction === 'debit' ? 'credit' : 'debit',
        })),
      };
      validateEntry(input);
      return this.insertEntry(c, input, entryId);
    });
  }

  private async insertEntry(
    c: PoolClient,
    input: EntryInput,
    reversesEntryId: string | null,
  ): Promise<Entry> {
    const hash = requestHash(input, reversesEntryId);

    // Idempotency: lock on the key so two concurrent identical calls serialise.
    await c.query('SELECT pg_advisory_xact_lock(hashtextextended($1, 42))', [input.idempotencyKey]);
    const existing = await c.query<{ id: string; request_hash: string }>(
      'SELECT id, request_hash FROM ledger.entries WHERE idempotency_key = $1',
      [input.idempotencyKey],
    );
    if (existing.rows[0]) {
      if (existing.rows[0].request_hash !== hash) {
        throw new LedgerError(
          'idempotency_conflict',
          `idempotency key ${input.idempotencyKey} was used for a different entry`,
        );
      }
      const entry = await this.getEntry(existing.rows[0].id, c);
      return { ...entry!, created: false };
    }

    if (reversesEntryId) {
      const already = await c.query('SELECT 1 FROM ledger.entries WHERE reverses_entry_id = $1', [
        reversesEntryId,
      ]);
      if (already.rowCount) {
        throw new LedgerError('already_reversed', `entry ${reversesEntryId} is already reversed`);
      }
    }

    // Resolve accounts (merchant payables are created on first use).
    const ids = new Map<string, number>();
    for (const line of input.lines) {
      if (ids.has(line.account)) continue;
      const spec = accountSpec(line.account);
      if (!spec) throw new LedgerError('unknown_account', `unknown account code ${line.account}`);
      ids.set(
        line.account,
        await ensureAccount(c, line.account, spec.name, spec.type, spec.merchantId ?? null),
      );
    }

    const row = await c.query<{ id: string; created_at: Date }>(
      `INSERT INTO ledger.entries
         (idempotency_key, request_hash, kind, effective_date, payment_id, post_ref,
          reverses_entry_id, memo, metadata)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
       RETURNING id, created_at`,
      [
        input.idempotencyKey,
        hash,
        input.kind,
        input.effectiveDate,
        input.paymentId ?? null,
        input.postRef ?? null,
        reversesEntryId,
        input.memo ?? null,
        JSON.stringify(input.metadata ?? {}),
      ],
    );
    const entryId = row.rows[0]!.id;

    // Aggregate per account, then update balances in account-id order to avoid deadlocks.
    const perAccount = new Map<number, { d: number; c: number }>();
    for (const line of input.lines) {
      const accountId = ids.get(line.account)!;
      await c.query(
        'INSERT INTO ledger.postings (entry_id, account_id, direction, amount) VALUES ($1, $2, $3, $4)',
        [entryId, accountId, line.direction === 'debit' ? 'D' : 'C', line.amount],
      );
      const t = perAccount.get(accountId) ?? { d: 0, c: 0 };
      if (line.direction === 'debit') t.d += line.amount;
      else t.c += line.amount;
      perAccount.set(accountId, t);
    }
    for (const [accountId, t] of [...perAccount.entries()].sort((a, b) => a[0] - b[0])) {
      await c.query(
        `UPDATE ledger.account_balances
            SET debit_total = debit_total + $2, credit_total = credit_total + $3, updated_at = now()
          WHERE account_id = $1`,
        [accountId, t.d, t.c],
      );
    }

    return {
      id: entryId,
      idempotencyKey: input.idempotencyKey,
      kind: input.kind,
      effectiveDate: input.effectiveDate,
      paymentId: input.paymentId ?? null,
      postRef: input.postRef ?? null,
      reversesEntryId,
      memo: input.memo ?? null,
      createdAt: row.rows[0]!.created_at,
      lines: input.lines.map((l) => ({ ...l })),
      created: true,
    };
  }

  async getEntry(id: string, executor: Queryable = this.pool): Promise<Entry | null> {
    const e = await executor.query(
      `SELECT id, idempotency_key, kind, effective_date, payment_id, post_ref, reverses_entry_id,
              memo, created_at
         FROM ledger.entries WHERE id = $1`,
      [id],
    );
    const r = e.rows[0];
    if (!r) return null;
    const lines = await executor.query<{ code: string; direction: 'D' | 'C'; amount: number }>(
      `SELECT a.code, p.direction, p.amount
         FROM ledger.postings p JOIN ledger.accounts a ON a.id = p.account_id
        WHERE p.entry_id = $1 ORDER BY p.id`,
      [id],
    );
    return {
      id: r.id,
      idempotencyKey: r.idempotency_key,
      kind: r.kind,
      effectiveDate: r.effective_date,
      paymentId: r.payment_id,
      postRef: r.post_ref,
      reversesEntryId: r.reverses_entry_id,
      memo: r.memo,
      createdAt: r.created_at,
      lines: lines.rows.map((l) => ({
        account: l.code,
        direction: l.direction === 'D' ? 'debit' : 'credit',
        amount: l.amount,
      })),
      created: false,
    };
  }

  async entriesForPayment(paymentId: string, executor: Queryable = this.pool): Promise<Entry[]> {
    const ids = await executor.query<{ id: string }>(
      'SELECT id FROM ledger.entries WHERE payment_id = $1 ORDER BY created_at, id',
      [paymentId],
    );
    const out: Entry[] = [];
    for (const { id } of ids.rows) out.push((await this.getEntry(id, executor))!);
    return out;
  }

  async balance(code: string, executor: Queryable = this.pool): Promise<Balance> {
    const r = await executor.query<{
      type: AccountType;
      debit_total: number;
      credit_total: number;
    }>(
      `SELECT a.type, b.debit_total, b.credit_total
         FROM ledger.accounts a JOIN ledger.account_balances b ON b.account_id = a.id
        WHERE a.code = $1`,
      [code],
    );
    const row = r.rows[0];
    if (!row) {
      const spec = accountSpec(code);
      if (!spec) throw new LedgerError('unknown_account', `unknown account code ${code}`);
      return { account: code, type: spec.type, debits: 0, credits: 0, balance: 0 };
    }
    return {
      account: code,
      type: row.type,
      debits: row.debit_total,
      credits: row.credit_total,
      balance: normalBalance(row.type, row.debit_total, row.credit_total),
    };
  }

  /** All account balances; debits always equal credits across the whole ledger. */
  async trialBalance(executor: Queryable = this.pool): Promise<Balance[]> {
    const r = await executor.query<{
      code: string;
      type: AccountType;
      debit_total: number;
      credit_total: number;
    }>(
      `SELECT a.code, a.type, b.debit_total, b.credit_total
         FROM ledger.accounts a JOIN ledger.account_balances b ON b.account_id = a.id
        ORDER BY a.code`,
    );
    return r.rows.map((row) => ({
      account: row.code,
      type: row.type,
      debits: row.debit_total,
      credits: row.credit_total,
      balance: normalBalance(row.type, row.debit_total, row.credit_total),
    }));
  }

  /** Problems found by recomputing totals from the journal; empty means healthy. */
  async verify(executor: Queryable = this.pool): Promise<string[]> {
    const r = await executor.query<{ problem: string }>('SELECT problem FROM ledger.verify()');
    return r.rows.map((x) => x.problem);
  }
}

export function normalBalance(type: AccountType, debits: number, credits: number): number {
  return type === 'asset' || type === 'expense' ? debits - credits : credits - debits;
}

async function ensureAccount(
  c: Queryable,
  code: string,
  name: string,
  type: AccountType,
  merchantId: string | null,
): Promise<number> {
  const found = await c.query<{ id: number }>('SELECT id FROM ledger.accounts WHERE code = $1', [
    code,
  ]);
  if (found.rows[0]) return found.rows[0].id;
  const ins = await c.query<{ id: number }>(
    `INSERT INTO ledger.accounts (code, name, type, merchant_id) VALUES ($1, $2, $3, $4)
     ON CONFLICT (code) DO UPDATE SET code = EXCLUDED.code
     RETURNING id`,
    [code, name, type, merchantId],
  );
  const id = ins.rows[0]!.id;
  await c.query(
    'INSERT INTO ledger.account_balances (account_id) VALUES ($1) ON CONFLICT DO NOTHING',
    [id],
  );
  return id;
}
