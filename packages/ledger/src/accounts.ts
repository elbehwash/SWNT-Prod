/**
 * Chart of accounts (Phase 3, "Ledger design"). Customer balances are not
 * ledger accounts: the money stays in the customer's own Egypt Post account.
 */
export type AccountType = 'asset' | 'liability' | 'revenue' | 'expense' | 'equity';

export interface AccountSpec {
  code: string;
  name: string;
  type: AccountType;
  merchantId?: string;
}

export const ACCOUNTS = {
  /** Swntq's settlement (transit) current account at Egypt Post. Reconciles to Post's statement daily. */
  transit: 'transit',
  /** Swntq's share of fees. Can go negative per payment when Post's minimum exceeds the Swntq fee. */
  swntqFeeRevenue: 'swntq_fee_revenue',
  /** Egypt Post's fee or share, owed until Post deducts it or is paid in settlement. */
  postFeePayable: 'post_fee_payable',
  /** VAT collected on Swntq's fee, paid to the Egyptian Tax Authority monthly. */
  vatPayable: 'vat_payable',
  /** Swntq's own bank account (revenue and VAT swept out of transit on Post's T+2 cycle). */
  swntqBank: 'swntq_bank',
  /** Unmatched items found by reconciliation. Must be zero after each day's work. */
  suspense: 'suspense',
} as const;

export const SYSTEM_ACCOUNTS: AccountSpec[] = [
  { code: ACCOUNTS.transit, name: 'Transit (settlement) account at Egypt Post', type: 'asset' },
  { code: ACCOUNTS.swntqFeeRevenue, name: 'Swntq fee revenue', type: 'revenue' },
  { code: ACCOUNTS.postFeePayable, name: 'Egypt Post fee payable', type: 'liability' },
  { code: ACCOUNTS.vatPayable, name: 'VAT payable', type: 'liability' },
  { code: ACCOUNTS.swntqBank, name: 'Swntq bank account', type: 'asset' },
  { code: ACCOUNTS.suspense, name: 'Suspense (unmatched items)', type: 'liability' },
];

const MERCHANT_PREFIX = 'merchant_payable:';
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function merchantPayable(merchantId: string): string {
  if (!UUID_RE.test(merchantId)) throw new Error(`merchant id must be a UUID, got ${merchantId}`);
  return `${MERCHANT_PREFIX}${merchantId.toLowerCase()}`;
}

export function accountSpec(code: string): AccountSpec | undefined {
  const system = SYSTEM_ACCOUNTS.find((a) => a.code === code);
  if (system) return system;
  if (code.startsWith(MERCHANT_PREFIX)) {
    const merchantId = code.slice(MERCHANT_PREFIX.length);
    if (!UUID_RE.test(merchantId)) return undefined;
    return { code, name: `Merchant payable ${merchantId}`, type: 'liability', merchantId };
  }
  return undefined;
}
