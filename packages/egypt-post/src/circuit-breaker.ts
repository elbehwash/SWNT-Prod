/**
 * Circuit breaker for calls to Egypt Post (Phase 4, resilience): when more than
 * `failureRate` of calls fail within `windowMs` (and at least `minCalls` were
 * made), the circuit opens and new calls fail fast for `openMs`. Then a few
 * trial calls are let through; one success closes it again.
 */
export interface CircuitBreakerOptions {
  windowMs: number;
  minCalls: number;
  failureRate: number; // 0..1
  openMs: number;
  halfOpenMaxCalls: number;
  now?: () => number;
}

export type CircuitState = 'closed' | 'open' | 'half_open';

export class CircuitOpenError extends Error {
  override name = 'CircuitOpenError';
}

export class CircuitBreaker {
  private events: { at: number; ok: boolean }[] = [];
  private openedAt: number | null = null;
  private halfOpenInFlight = 0;
  private readonly now: () => number;

  constructor(private readonly opts: CircuitBreakerOptions) {
    this.now = opts.now ?? Date.now;
  }

  static defaults(): CircuitBreakerOptions {
    return {
      windowMs: 60_000,
      minCalls: 10,
      failureRate: 0.2,
      openMs: 30_000,
      halfOpenMaxCalls: 3,
    };
  }

  get state(): CircuitState {
    if (this.openedAt === null) return 'closed';
    return this.now() - this.openedAt >= this.opts.openMs ? 'half_open' : 'open';
  }

  async run<T>(fn: () => Promise<T>, isFailure: (e: unknown) => boolean = () => true): Promise<T> {
    const state = this.state;
    if (state === 'open') throw new CircuitOpenError('Egypt Post circuit is open; failing fast');
    if (state === 'half_open') {
      if (this.halfOpenInFlight >= this.opts.halfOpenMaxCalls) {
        throw new CircuitOpenError('Egypt Post circuit is half-open; trial calls in progress');
      }
      this.halfOpenInFlight++;
    }
    try {
      const result = await fn();
      this.record(true, state);
      return result;
    } catch (e) {
      this.record(!isFailure(e), state);
      throw e;
    } finally {
      if (state === 'half_open') this.halfOpenInFlight--;
    }
  }

  private record(ok: boolean, stateAtStart: CircuitState): void {
    const now = this.now();
    if (stateAtStart === 'half_open') {
      if (ok) {
        this.openedAt = null;
        this.events = [];
      } else {
        this.openedAt = now;
      }
      return;
    }
    this.events.push({ at: now, ok });
    this.events = this.events.filter((e) => now - e.at <= this.opts.windowMs);
    const failures = this.events.filter((e) => !e.ok).length;
    if (
      this.events.length >= this.opts.minCalls &&
      failures / this.events.length > this.opts.failureRate
    ) {
      this.openedAt = now;
    }
  }
}
