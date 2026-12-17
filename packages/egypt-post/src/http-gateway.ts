/**
 * Real Egypt Post client: XML over HTTPS (mutual TLS in production) to IBM App
 * Connect. Only this class talks to Post; in Kubernetes only the post-adapter
 * pods have a network route to it.
 */
import { readFileSync } from 'node:fs';
import { Agent, fetch as undiciFetch } from 'undici';
import { CircuitBreaker, CircuitOpenError, type CircuitBreakerOptions } from './circuit-breaker.js';
import {
  POST_STATUS,
  PostOperationUnavailableError,
  PostOutcomeUnknownError,
  PostUnavailableError,
  type BalanceInquiryRequest,
  type BalanceInquiryResult,
  type CreditRequest,
  type CreditResult,
  type EgyptPostGateway,
  type ExecuteRequest,
  type ExecuteResult,
  type GatewayCapabilities,
  type PostOperation,
  type RegisterRequest,
  type RegisterResult,
  type ReverseRequest,
  type ReverseResult,
  type StatementRequest,
  type StatementResult,
  type StatusInquiryRequest,
  type StatusInquiryResult,
} from './types.js';
import {
  amount,
  encode,
  int,
  items,
  parseRoot,
  str,
  toAccount,
  toStatementLine,
  XmlError,
} from './xml.js';

export interface HttpGatewayOptions {
  baseUrl: string;
  timeoutMs?: number;
  /** Enable the pending operations. Only true against the simulator. */
  extensionsEnabled?: boolean;
  tls?: { certFile?: string; keyFile?: string; caFile?: string };
  circuitBreaker?: CircuitBreakerOptions | false;
  /** Max concurrent calls (agreed with Post). */
  maxConnections?: number;
  onCall?: (log: CallLog) => void;
}

export interface CallLog {
  operation: PostOperation;
  msgId: string;
  trxId?: string;
  durationMs: number;
  outcome: 'ok' | 'error';
  status?: number;
  error?: string;
}

const PATHS: Record<PostOperation, string> = {
  register: '/enpo/swntq/register',
  execute: '/enpo/swntq/payment/execute',
  reverse: '/enpo/swntq/payment/reverse',
  // EXTENSIONS: proposed paths, served by the simulator only
  statusInquiry: '/enpo/swntq/payment/status',
  balanceInquiry: '/enpo/swntq/account/balance',
  credit: '/enpo/swntq/payment/credit',
  statement: '/enpo/swntq/statement',
};

const REFUSED = new Set(['ECONNREFUSED', 'ENOTFOUND', 'EAI_AGAIN', 'EHOSTUNREACH', 'ENETUNREACH']);

export class HttpEgyptPostGateway implements EgyptPostGateway {
  private readonly agent: Agent;
  private readonly breaker: CircuitBreaker | null;
  private readonly timeoutMs: number;

  constructor(private readonly opts: HttpGatewayOptions) {
    this.timeoutMs = opts.timeoutMs ?? 10_000;
    const tls = opts.tls ?? {};
    this.agent = new Agent({
      connections: opts.maxConnections ?? 50,
      connect: {
        cert: tls.certFile ? readFileSync(tls.certFile) : undefined,
        key: tls.keyFile ? readFileSync(tls.keyFile) : undefined,
        ca: tls.caFile ? readFileSync(tls.caFile) : undefined,
      },
    });
    this.breaker =
      opts.circuitBreaker === false
        ? null
        : new CircuitBreaker(opts.circuitBreaker ?? CircuitBreaker.defaults());
  }

  capabilities(): GatewayCapabilities {
    const ext = !!this.opts.extensionsEnabled;
    return {
      register: true,
      execute: true,
      reverse: true,
      statusInquiry: ext,
      balanceInquiry: ext,
      credit: ext,
      statement: ext,
    };
  }

  private requireExtension(op: PostOperation): void {
    if (!this.opts.extensionsEnabled) throw new PostOperationUnavailableError(op);
  }

  private async call(
    op: PostOperation,
    body: string,
    ids: { msgId: string; trxId?: string },
  ): Promise<string> {
    const started = Date.now();
    const exec = async () => {
      let res;
      try {
        res = await undiciFetch(new URL(PATHS[op], this.opts.baseUrl), {
          method: 'POST',
          headers: { 'content-type': 'application/xml; charset=utf-8', accept: 'application/xml' },
          body,
          dispatcher: this.agent,
          signal: AbortSignal.timeout(this.timeoutMs),
        });
      } catch (e) {
        const err = e as Error & { cause?: { code?: string } };
        if (err.cause?.code && REFUSED.has(err.cause.code)) {
          throw new PostUnavailableError(`Egypt Post unreachable (${err.cause.code})`);
        }
        if (err.name === 'TimeoutError' || err.name === 'AbortError') {
          throw new PostOutcomeUnknownError(`no reply from Egypt Post within ${this.timeoutMs} ms`);
        }
        throw new PostOutcomeUnknownError(`network error talking to Egypt Post: ${err.message}`);
      }
      const text = await res.text().catch(() => {
        throw new PostOutcomeUnknownError('reply from Egypt Post was cut off');
      });
      if (res.status === 404 && op !== 'register' && op !== 'execute' && op !== 'reverse') {
        throw new PostOperationUnavailableError(op);
      }
      if (!res.ok) throw new PostOutcomeUnknownError(`Egypt Post replied HTTP ${res.status}`);
      return text;
    };
    try {
      const text = this.breaker
        ? await this.breaker.run(exec, (e) => !(e instanceof PostOperationUnavailableError))
        : await exec();
      this.opts.onCall?.({
        operation: op,
        ...ids,
        durationMs: Date.now() - started,
        outcome: 'ok',
      });
      return text;
    } catch (e) {
      const err = e instanceof CircuitOpenError ? new PostUnavailableError(e.message) : e;
      this.opts.onCall?.({
        operation: op,
        ...ids,
        durationMs: Date.now() - started,
        outcome: 'error',
        error: (err as Error).message,
      });
      throw err;
    }
  }

  /** An unreadable reply to a money call leaves the outcome unknown. */
  private decode<T>(fn: () => T): T {
    try {
      return fn();
    } catch (e) {
      if (e instanceof XmlError)
        throw new PostOutcomeUnknownError(`unreadable reply from Egypt Post: ${e.message}`);
      throw e;
    }
  }

  async register(req: RegisterRequest): Promise<RegisterResult> {
    const xml = await this.call('register', encode.register(req), { msgId: req.msgId });
    return this.decode(() => {
      const n = parseRoot(xml, 'RegisterResp');
      const status = int(n, 'Status');
      const ok = status === POST_STATUS.OK || status === POST_STATUS.ALREADY_REGISTERED;
      return {
        msgId: str(n, 'MsgId', false),
        status,
        cause: str(n, 'Cause', false),
        regId: str(n, 'regID', false) || null,
        accounts: ok ? items(n, 'Accounts').map(toAccount) : [],
        ok,
      };
    });
  }

  async execute(req: ExecuteRequest): Promise<ExecuteResult> {
    const xml = await this.call('execute', encode.execute(req), {
      msgId: req.msgId,
      trxId: req.trxId,
    });
    return this.decode(() => {
      const n = parseRoot(xml, 'PaymentResp');
      const status = int(n, 'Status');
      const refNum = str(n, 'RefNum', false) || null;
      if (status === POST_STATUS.OK && !refNum) {
        throw new XmlError('success without RefNum');
      }
      return {
        msgId: str(n, 'MsgId', false),
        status,
        cause: str(n, 'Cause', false),
        refNum,
        outcome: status === POST_STATUS.OK ? 'succeeded' : 'rejected',
      };
    });
  }

  async reverse(req: ReverseRequest): Promise<ReverseResult> {
    const xml = await this.call('reverse', encode.reverse(req), {
      msgId: req.msgId,
      trxId: req.orgTransId,
    });
    return this.decode(() => {
      const n = parseRoot(xml, 'ReverseResp');
      const status = int(n, 'Status');
      const outcome =
        status === POST_STATUS.OK
          ? 'reversed'
          : status === POST_STATUS.REFERENCE_NOT_FOUND
            ? 'reference_not_found'
            : status === POST_STATUS.REGISTRATION_NOT_FOUND
              ? 'registration_not_found'
              : 'rejected';
      return { msgId: str(n, 'MsgId', false), status, cause: str(n, 'Cause', false), outcome };
    });
  }

  async statusInquiry(req: StatusInquiryRequest): Promise<StatusInquiryResult> {
    this.requireExtension('statusInquiry');
    const xml = await this.call('statusInquiry', encode.statusInquiry(req), req);
    return this.decode(() => {
      const n = parseRoot(xml, 'StatusInqResp');
      const st = str(n, 'TrxState');
      const state = st === 'D' ? 'done' : st === 'R' ? 'reversed' : st === 'N' ? 'not_done' : null;
      if (!state) throw new XmlError(`unknown TrxState ${st}`);
      return {
        state,
        refNum: str(n, 'RefNum', false) || null,
        amount: str(n, 'Amt', false) ? amount(n, 'Amt') : null,
      };
    });
  }

  async balanceInquiry(req: BalanceInquiryRequest): Promise<BalanceInquiryResult> {
    this.requireExtension('balanceInquiry');
    const xml = await this.call('balanceInquiry', encode.balanceInquiry(req), { msgId: req.msgId });
    return this.decode(() => ({ available: amount(parseRoot(xml, 'BalanceInqResp'), 'AvailBal') }));
  }

  async credit(req: CreditRequest): Promise<CreditResult> {
    this.requireExtension('credit');
    const xml = await this.call('credit', encode.credit(req), req);
    return this.decode(() => {
      const n = parseRoot(xml, 'CreditResp');
      const status = int(n, 'Status');
      return {
        status,
        cause: str(n, 'Cause', false),
        refNum: str(n, 'RefNum', false) || null,
        outcome: status === POST_STATUS.OK ? 'succeeded' : 'rejected',
      };
    });
  }

  async statement(req: StatementRequest): Promise<StatementResult> {
    this.requireExtension('statement');
    const xml = await this.call('statement', encode.statement(req), { msgId: `stmt-${req.date}` });
    return this.decode(() => {
      const n = parseRoot(xml, 'StatementResp');
      return {
        date: str(n, 'StmtDate'),
        openingBalance: amount(n, 'OpeningBal'),
        closingBalance: amount(n, 'ClosingBal'),
        lines: items(n, 'Lines').map(toStatementLine),
      };
    });
  }

  async close(): Promise<void> {
    await this.agent.close();
  }
}
