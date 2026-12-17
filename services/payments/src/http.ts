import type { Response } from 'express';
import type { StoredResponse } from './idempotency.js';

/** Send an idempotent result (possibly a replay, possibly a stored error). */
export function sendStored(res: Response, out: StoredResponse) {
  res.status(out.status);
  if (out.replayed) res.setHeader('Idempotent-Replayed', 'true');
  if (out.status >= 400) res.type('application/problem+json');
  return out.body;
}
