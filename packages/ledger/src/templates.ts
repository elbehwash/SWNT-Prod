/**
 * Posting templates: the only places that decide which accounts a business
 * event touches. Each returns balanced lines (validated again by Ledger.post).
 */
import type { Piastres } from '@swntq/money';
import { ACCOUNTS, merchantPayable } from './accounts.js';
import type { PostingInput } from './index.js';

/** The figures a captured payment books; structurally a FeeBreakdown from @swntq/fees. */
export interface CapturedPaymentFigures {
  customerPays: Piastres;
  merchantReceives: Piastres;
  postFee: Piastres;
  swntqNet: Piastres;
  vat: Piastres;
}

function line(account: string, direction: 'debit' | 'credit', amount: Piastres): PostingInput[] {
  if (amount === 0) return [];
  if (amount < 0)
    return [{ account, direction: direction === 'debit' ? 'credit' : 'debit', amount: -amount }];
  return [{ account, direction, amount }];
}

/**
 * Egypt Post debited the customer into the transit account.
 *   Dr transit              customer pays
 *   Cr merchant payable     merchant receives
 *   Cr Post fee payable     Post's fee
 *   Cr Swntq fee revenue    Swntq net (a debit when negative)
 *   Cr VAT payable          VAT on Swntq's fee
 * When Post deducts its fee at source (fee fields in payment/execute), the
 * Post fee is settled in the same entry: Dr Post fee payable, Cr transit.
 */
export function capturedPaymentLines(
  merchantId: string,
  f: CapturedPaymentFigures,
  opts: { postFeeDeductedAtSource: boolean },
): PostingInput[] {
  if (f.customerPays !== f.merchantReceives + f.postFee + f.swntqNet + f.vat) {
    throw new Error('fee figures do not add up to what the customer pays');
  }
  const lines = [
    ...line(ACCOUNTS.transit, 'debit', f.customerPays),
    ...line(merchantPayable(merchantId), 'credit', f.merchantReceives),
    ...line(ACCOUNTS.postFeePayable, 'credit', f.postFee),
    ...line(ACCOUNTS.swntqFeeRevenue, 'credit', f.swntqNet),
    ...line(ACCOUNTS.vatPayable, 'credit', f.vat),
  ];
  if (opts.postFeeDeductedAtSource && f.postFee > 0) {
    lines.push(
      { account: ACCOUNTS.postFeePayable, direction: 'debit', amount: f.postFee },
      { account: ACCOUNTS.transit, direction: 'credit', amount: f.postFee },
    );
  }
  return lines;
}

/** Daily payout: Egypt Post credited the merchant's account from transit. */
export function merchantPayoutLines(merchantId: string, amount: Piastres): PostingInput[] {
  return [
    { account: merchantPayable(merchantId), direction: 'debit', amount },
    { account: ACCOUNTS.transit, direction: 'credit', amount },
  ];
}

/** Post's accumulated fees paid in the daily settlement (when not deducted at source). */
export function postFeeSettlementLines(amount: Piastres): PostingInput[] {
  return [
    { account: ACCOUNTS.postFeePayable, direction: 'debit', amount },
    { account: ACCOUNTS.transit, direction: 'credit', amount },
  ];
}

/** Swntq's revenue and VAT swept from transit to Swntq's bank (T+2). */
export function revenueSweepLines(amount: Piastres): PostingInput[] {
  return [
    { account: ACCOUNTS.swntqBank, direction: 'debit', amount },
    { account: ACCOUNTS.transit, direction: 'credit', amount },
  ];
}

/** An amount on Post's statement with no matching Swntq payment. */
export function unmatchedPostCreditLines(amount: Piastres): PostingInput[] {
  return [
    { account: ACCOUNTS.transit, direction: 'debit', amount },
    { account: ACCOUNTS.suspense, direction: 'credit', amount },
  ];
}
