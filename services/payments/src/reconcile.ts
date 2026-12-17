/**
 * Daily reconciliation (Phase 4): match every movement Swntq's ledger made on
 * the transit account for a business day against Egypt Post's statement of
 * that account, one line at a time. Pure function; the service loads the data.
 */
import type { Piastres } from '@swntq/money';

export interface ExpectedMovement {
  trxId: string;
  direction: 'credit' | 'debit'; // as seen on the transit account statement
  amount: Piastres;
  postRef: string | null;
}

export interface StatementMovement {
  trxId: string | null;
  refNum: string;
  direction: 'credit' | 'debit';
  amount: Piastres;
}

export type ReconResult = 'matched' | 'missing_at_post' | 'missing_at_swntq' | 'amount_mismatch';

export interface ReconItem {
  result: ReconResult;
  trxId: string | null;
  direction: 'credit' | 'debit';
  swntqAmount: Piastres | null;
  postAmount: Piastres | null;
  postRef: string | null;
}

export interface ReconSummary {
  matched: number;
  missingAtPost: number;
  missingAtSwntq: number;
  amountMismatch: number;
  swntqNet: Piastres;
  postNet: Piastres;
  balanced: boolean;
}

const signed = (d: 'credit' | 'debit', a: number) => (d === 'credit' ? a : -a);

export function reconcile(
  expected: readonly ExpectedMovement[],
  statement: readonly StatementMovement[],
): { items: ReconItem[]; summary: ReconSummary } {
  const items: ReconItem[] = [];
  // Bucket statement lines by (trxId, direction); lines without TrxId match by RefNum.
  const byKey = new Map<string, StatementMovement[]>();
  const keyOf = (trxId: string | null, refNum: string | null, d: string) =>
    trxId ? `t:${trxId}:${d}` : `r:${refNum}:${d}`;
  for (const s of statement) {
    const k = keyOf(s.trxId, s.refNum, s.direction);
    byKey.set(k, [...(byKey.get(k) ?? []), s]);
  }

  for (const e of expected) {
    let k = keyOf(e.trxId, null, e.direction);
    let bucket = byKey.get(k);
    if (!bucket?.length && e.postRef) {
      k = keyOf(null, e.postRef, e.direction);
      bucket = byKey.get(k);
    }
    const s = bucket?.shift();
    if (!s) {
      items.push({
        result: 'missing_at_post',
        trxId: e.trxId,
        direction: e.direction,
        swntqAmount: e.amount,
        postAmount: null,
        postRef: e.postRef,
      });
    } else {
      items.push({
        result: s.amount === e.amount ? 'matched' : 'amount_mismatch',
        trxId: e.trxId,
        direction: e.direction,
        swntqAmount: e.amount,
        postAmount: s.amount,
        postRef: s.refNum,
      });
    }
  }
  for (const rest of byKey.values()) {
    for (const s of rest) {
      items.push({
        result: 'missing_at_swntq',
        trxId: s.trxId,
        direction: s.direction,
        swntqAmount: null,
        postAmount: s.amount,
        postRef: s.refNum,
      });
    }
  }

  const count = (r: ReconResult) => items.filter((i) => i.result === r).length;
  const swntqNet = expected.reduce((t, e) => t + signed(e.direction, e.amount), 0);
  const postNet = statement.reduce((t, s) => t + signed(s.direction, s.amount), 0);
  const summary: ReconSummary = {
    matched: count('matched'),
    missingAtPost: count('missing_at_post'),
    missingAtSwntq: count('missing_at_swntq'),
    amountMismatch: count('amount_mismatch'),
    swntqNet,
    postNet,
    balanced: false,
  };
  summary.balanced =
    summary.missingAtPost + summary.missingAtSwntq + summary.amountMismatch === 0 &&
    swntqNet === postNet;
  return { items, summary };
}
