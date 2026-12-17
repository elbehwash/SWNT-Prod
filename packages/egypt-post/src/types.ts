import type { Piastres } from '@swntq/money';

/**
 * Egypt Post (ENPO) operations as Swntq uses them. The first three exist in
 * Post's API today (XML over IBM App Connect). The rest are not offered by Post
 * yet: they are part of this interface so the payment core is written against
 * them now, the simulator implements them, and the real client reports them as
 * unavailable until Post ships them.
 */
export interface EgyptPostGateway {
  /** Exists: POST /enpo/swntq/register */
  register(req: RegisterRequest): Promise<RegisterResult>;
  /** Exists: POST /enpo/swntq/payment/execute */
  execute(req: ExecuteRequest): Promise<ExecuteResult>;
  /** Exists: POST /enpo/swntq/payment/reverse */
  reverse(req: ReverseRequest): Promise<ReverseResult>;

  /** PENDING at Post: status of a payment by TrxId (needed so a timeout is never retried blindly). */
  statusInquiry(req: StatusInquiryRequest): Promise<StatusInquiryResult>;
  /** PENDING at Post: balance of a linked account (Addendum 2, item 5). */
  balanceInquiry(req: BalanceInquiryRequest): Promise<BalanceInquiryResult>;
  /** PENDING at Post: credit an account from Swntq's transit account (merchant payouts). */
  credit(req: CreditRequest): Promise<CreditResult>;
  /** PENDING at Post: daily statement of the transit account (reconciliation, contract clause 3). */
  statement(req: StatementRequest): Promise<StatementResult>;

  /** Which operations this gateway can actually perform. */
  capabilities(): GatewayCapabilities;
}

export const EXISTING_OPERATIONS = ['register', 'execute', 'reverse'] as const;
export const PENDING_OPERATIONS = [
  'statusInquiry',
  'balanceInquiry',
  'credit',
  'statement',
] as const;
export type PostOperation =
  (typeof EXISTING_OPERATIONS)[number] | (typeof PENDING_OPERATIONS)[number];

export type GatewayCapabilities = Record<PostOperation, boolean>;

/** Post status codes seen in the test API. Others are treated as rejections with Post's Cause. */
export const POST_STATUS = {
  OK: 0,
  ALREADY_REGISTERED: 2,
  REGISTRATION_NOT_FOUND: 11,
  REFERENCE_NOT_FOUND: 15,
} as const;

export type CustomerType = 'I' | 'C'; // individual / company (only I seen so far; to confirm with Post)

export interface RegisterRequest {
  msgId: string;
  identityNum: string; // national ID (14 digits)
  mobileNum: string;
  customerName: string;
  customerType: CustomerType;
}

export type AccountKind = 'current' | 'savings' | 'unknown';

export interface PostAccount {
  accountNumber: string;
  /** Raw AccountStatus from Post; only "0" (active) is known so far. */
  accountStatus: string;
  /** Raw AccountType text from Post (Arabic), kept for display. */
  accountType: string;
  kind: AccountKind;
  /** Only active current accounts can pay or receive (Addendum 2, item 3). */
  eligible: boolean;
}

export interface RegisterResult {
  msgId: string;
  status: number;
  cause: string;
  regId: string | null;
  accounts: PostAccount[];
  /** status 0 (new) or 2 (already registered): both return the current account list */
  ok: boolean;
}

export interface ExecuteRequest {
  msgId: string; // new per attempt
  trxId: string; // = Swntq payment id, stable across attempts
  regId: string;
  acctNum: string;
  /** Meaning of C/D to be confirmed with Post; the test collection uses C. */
  trnsCode: string;
  /** Meaning to be confirmed with Post; the test collection uses P. */
  operationCode: string;
  amount: Piastres;
  beneficiaryFees: Piastres;
  companyFees: Piastres;
}

export interface ExecuteResult {
  msgId: string;
  status: number;
  cause: string;
  refNum: string | null;
  outcome: 'succeeded' | 'rejected';
}

export interface ReverseRequest {
  msgId: string;
  regId: string;
  orgTransId: string; // the original TrxId
}

export interface ReverseResult {
  msgId: string;
  status: number;
  cause: string;
  outcome: 'reversed' | 'reference_not_found' | 'registration_not_found' | 'rejected';
}

export interface StatusInquiryRequest {
  msgId: string;
  trxId: string;
}
export interface StatusInquiryResult {
  state: 'done' | 'not_done' | 'reversed';
  refNum: string | null;
  amount: Piastres | null;
}

export interface BalanceInquiryRequest {
  msgId: string;
  regId: string;
  acctNum: string;
}
export interface BalanceInquiryResult {
  available: Piastres;
}

export interface CreditRequest {
  msgId: string;
  trxId: string;
  acctNum: string;
  amount: Piastres;
  narrative: string;
}
export interface CreditResult {
  status: number;
  cause: string;
  refNum: string | null;
  outcome: 'succeeded' | 'rejected';
}

export interface StatementRequest {
  date: string; // YYYY-MM-DD, business day
}
export interface StatementLine {
  refNum: string;
  trxId: string | null;
  direction: 'credit' | 'debit'; // as seen on Swntq's transit account
  amount: Piastres;
  postedAt: string;
  narrative: string;
}
export interface StatementResult {
  date: string;
  openingBalance: Piastres;
  closingBalance: Piastres;
  lines: StatementLine[];
}

// ---------------------------------------------------------------- errors

/** Base class. `retryable` says whether sending the same request again is safe. */
export class PostError extends Error {
  override name = 'PostError';
  constructor(
    public readonly code:
      | 'post_outcome_unknown'
      | 'post_unavailable'
      | 'post_operation_unavailable'
      | 'post_protocol_error',
    message: string,
  ) {
    super(message);
  }
}

/** The request may or may not have been processed (timeout, reset, unreadable reply).
 * For a payment this means Unknown: never execute again, resolve by status inquiry. */
export class PostOutcomeUnknownError extends PostError {
  override name = 'PostOutcomeUnknownError';
  constructor(message: string) {
    super('post_outcome_unknown', message);
  }
}

/** Post was definitely not reached (connection refused, circuit open). Safe to fail the payment. */
export class PostUnavailableError extends PostError {
  override name = 'PostUnavailableError';
  constructor(message: string) {
    super('post_unavailable', message);
  }
}

/** The operation does not exist in Post's API yet. */
export class PostOperationUnavailableError extends PostError {
  override name = 'PostOperationUnavailableError';
  constructor(public readonly operation: PostOperation) {
    super(
      'post_operation_unavailable',
      `Egypt Post does not offer "${operation}" yet; it is simulated only (see docs/egypt-post-adapter.md)`,
    );
  }
}
