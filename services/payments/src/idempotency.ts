/**
 * Idempotency-Key handling (Phase 3, API design): every POST that creates or
 * moves money carries a key. Same key + same body returns the stored response;
 * same key + different body is 409; a second call while the first is still
 * running is 409 request_in_progress. Keys are kept 7 days.
 */
import type { Pool } from '@swntq/db';
import { isUniqueViolation } from '@swntq/db';
import { AppError } from './errors.js';
import { sha256 } from './crypto.js';

export interface StoredResponse {
  status: number;
  body: unknown;
  replayed: boolean;
}

const KEY_RE = /^[A-Za-z0-9_\-:.]{8,128}$/;

function stableStringify(v: unknown): string {
  if (Array.isArray(v)) return `[${v.map(stableStringify).join(',')}]`;
  if (v && typeof v === 'object') {
    return `{${Object.keys(v as object)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${stableStringify((v as Record<string, unknown>)[k])}`)
      .join(',')}}`;
  }
  return JSON.stringify(v ?? null);
}

export class IdempotencyStore {
  constructor(private readonly pool: Pool) {}

  /**
   * Run `fn` at most once per (scope, key). Errors that are the caller's fault
   * (4xx AppErrors) are stored too, so a retry gets the same answer; unexpected
   * errors release the key so the request can be retried.
   */
  async run(
    scope: string,
    key: string | undefined,
    request: unknown,
    fn: () => Promise<{ status: number; body: unknown }>,
  ): Promise<StoredResponse> {
    if (!key) throw new AppError('idempotency_key_required');
    if (!KEY_RE.test(key))
      throw new AppError(
        'validation_failed',
        'Idempotency-Key must be 8-128 characters [A-Za-z0-9_-:.]',
      );
    const hash = sha256(stableStringify(request));

    try {
      await this.pool.query(
        'INSERT INTO payments.idempotency_keys (scope, key, request_hash) VALUES ($1, $2, $3)',
        [scope, key, hash],
      );
    } catch (e) {
      if (!isUniqueViolation(e)) throw e;
      const r = await this.pool.query<{
        request_hash: string;
        status_code: number | null;
        response: unknown;
        created_at: Date;
      }>(
        'SELECT request_hash, status_code, response, created_at FROM payments.idempotency_keys WHERE scope = $1 AND key = $2',
        [scope, key],
      );
      const row = r.rows[0];
      if (!row) return this.run(scope, key, request, fn); // expired between insert and select
      if (row.request_hash !== hash) throw new AppError('idempotency_conflict');
      if (row.status_code === null) throw new AppError('request_in_progress');
      return { status: row.status_code, body: row.response, replayed: true };
    }

    let result: { status: number; body: unknown };
    try {
      result = await fn();
    } catch (e) {
      if (e instanceof AppError && e.status < 500) {
        const { problem } = await import('./errors.js');
        const p = problem(e.code, e.detail, e.extra);
        await this.save(scope, key, p.status, p.body);
        throw e;
      }
      await this.pool.query('DELETE FROM payments.idempotency_keys WHERE scope = $1 AND key = $2', [
        scope,
        key,
      ]);
      throw e;
    }
    await this.save(scope, key, result.status, result.body);
    return { ...result, replayed: false };
  }

  private async save(scope: string, key: string, status: number, body: unknown) {
    await this.pool.query(
      'UPDATE payments.idempotency_keys SET status_code = $3, response = $4 WHERE scope = $1 AND key = $2',
      [scope, key, status, JSON.stringify(body)],
    );
  }

  async purgeOlderThan(days = 7): Promise<number> {
    const r = await this.pool.query(
      `DELETE FROM payments.idempotency_keys WHERE created_at < now() - make_interval(days => $1)`,
      [days],
    );
    return r.rowCount ?? 0;
  }
}
