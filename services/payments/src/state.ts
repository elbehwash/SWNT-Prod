/** Payment states (Phase 3, "Payment states"). One state machine for every method. */
export const PAYMENT_STATUSES = [
  'awaiting_payer',
  'processing',
  'unknown',
  'succeeded',
  'failed',
  'declined',
  'expired',
  'cancelled',
  'refunded',
] as const;
export type PaymentStatus = (typeof PAYMENT_STATUSES)[number];

const TRANSITIONS: Record<PaymentStatus, readonly PaymentStatus[]> = {
  awaiting_payer: ['processing', 'declined', 'expired', 'cancelled'],
  // processing -> failed covers Post rejections and "Post unreachable" (nothing was sent)
  processing: ['succeeded', 'failed', 'unknown'],
  // unknown is resolved only by status inquiry (or the agreed reversal fallback), never by re-executing
  unknown: ['succeeded', 'failed'],
  succeeded: ['refunded'],
  failed: [],
  declined: [],
  expired: [],
  cancelled: [],
  refunded: [],
};

export function canTransition(from: PaymentStatus, to: PaymentStatus): boolean {
  return TRANSITIONS[from].includes(to);
}

export function isFinal(s: PaymentStatus): boolean {
  return TRANSITIONS[s].length === 0;
}

export class InvalidTransitionError extends Error {
  override name = 'InvalidTransitionError';
  constructor(
    public readonly from: PaymentStatus,
    public readonly to: PaymentStatus,
  ) {
    super(`payment cannot move from ${from} to ${to}`);
  }
}

export function assertTransition(from: PaymentStatus, to: PaymentStatus): void {
  if (!canTransition(from, to)) throw new InvalidTransitionError(from, to);
}
