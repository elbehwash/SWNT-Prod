/**
 * Egypt Post simulator. Speaks the same XML as Post's App Connect API for
 * register, payment/execute and payment/reverse, and Swntq's proposed XML for
 * the operations Post does not offer yet (status, balance, credit, statement).
 *
 * All data is synthetic and generated on the fly: any 14-digit national ID can
 * register and gets one current and one savings account with EGP 10,000.
 *
 * Scenarios, chosen by the piastres of the amount (Amt):
 *   .51  rejected: insufficient balance (status 51)
 *   .52  rejected: account blocked (status 52)
 *   .13  Post debits the customer but the reply arrives after hangMs (a timeout at Swntq)
 *   .14  no reply within hangMs and nothing is debited
 *   .50  Post returns HTTP 500 after debiting (unknown outcome at Swntq)
 * Assumptions to confirm with Egypt Post (Phase 4 questions): the customer is
 * debited Amt; BenficaryFees is Post's fee kept at source; the transit account
 * is credited Amt - BenficaryFees; CompanyFees is informational.
 */
import { createHash, randomInt } from 'node:crypto';
import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { buildReply, parseRoot, xmlAmount, xmlStr } from '@swntq/egypt-post';
import { toDecimalString, type Piastres } from '@swntq/money';

export interface SimAccount {
  accountNumber: string;
  type: string; // Arabic, as Post returns it
  status: string;
  balance: Piastres;
}

interface SimCustomer {
  regId: string;
  identityNum: string;
  mobileNum: string;
  name: string;
  accounts: SimAccount[];
}

interface SimTrx {
  trxId: string;
  regId: string;
  acctNum: string;
  amount: Piastres;
  postFee: Piastres;
  refNum: string;
  state: 'D' | 'R';
  at: Date;
}

interface StatementEntry {
  refNum: string;
  trxId: string | null;
  drcr: 'C' | 'D';
  amount: Piastres;
  at: Date;
  narrative: string;
}

export interface SimulatorOptions {
  /** Delay for the timeout scenarios; longer than the client's timeout. */
  hangMs?: number;
  startingBalance?: Piastres;
  transitOpeningBalance?: Piastres;
  now?: () => Date;
}

const CURRENT = 'جارى بدون عائد';
const SAVINGS = 'توفير';

function digits(seed: string, n: number): string {
  const h = createHash('sha256').update(seed).digest();
  let out = '';
  for (let i = 0; out.length < n; i++) out += (h[i % h.length]! % 10).toString();
  return (out[0] === '0' ? '1' : '') + out.slice(out[0] === '0' ? 1 : 0, n);
}

function cairoDate(at: Date): string {
  const p = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Africa/Cairo',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(at);
  const g = (t: string) => p.find((x) => x.type === t)!.value;
  return `${g('year')}-${g('month')}-${g('day')}`;
}

export class PostSimulator {
  private customers = new Map<string, SimCustomer>(); // by identityNum
  private byRegId = new Map<string, SimCustomer>();
  private trx = new Map<string, SimTrx>();
  private statementEntries: StatementEntry[] = [];
  private extraAccounts = new Map<string, SimAccount>(); // payout accounts not tied to a registration
  private server: Server | null = null;
  readonly calls: { path: string; at: Date }[] = [];

  constructor(private readonly opts: SimulatorOptions = {}) {}

  private now() {
    return this.opts.now?.() ?? new Date();
  }

  reset(): void {
    this.customers.clear();
    this.byRegId.clear();
    this.trx.clear();
    this.statementEntries = [];
    this.extraAccounts.clear();
    this.calls.length = 0;
  }

  /** Test helper: find an account by number. */
  account(acctNum: string): SimAccount | undefined {
    for (const c of this.customers.values()) {
      const a = c.accounts.find((x) => x.accountNumber === acctNum);
      if (a) return a;
    }
    return this.extraAccounts.get(acctNum);
  }

  setBalance(acctNum: string, balance: Piastres): void {
    const a = this.account(acctNum);
    if (!a) throw new Error(`no such account ${acctNum}`);
    a.balance = balance;
  }

  setAccountStatus(acctNum: string, status: string): void {
    const a = this.account(acctNum);
    if (!a) throw new Error(`no such account ${acctNum}`);
    a.status = status;
  }

  transaction(trxId: string): SimTrx | undefined {
    return this.trx.get(trxId);
  }

  // ------------------------------------------------------------ operations

  private register(xml: string): string {
    const n = parseRoot(xml, 'RegisterReq');
    const msgId = xmlStr(n, 'MsgId');
    const identityNum = xmlStr(n, 'IdentityNum');
    const mobileNum = xmlStr(n, 'MobileNum');
    const name = xmlStr(n, 'CustomerName');
    if (!/^\d{14}$/.test(identityNum)) {
      return buildReply('RegisterResp', {
        MsgId: msgId,
        Status: 30,
        Cause: 'Invalid identity number',
      });
    }
    let c = this.customers.get(identityNum);
    const existed = !!c;
    if (!c) {
      const regId = digits(`reg:${identityNum}`, 16);
      c = {
        regId,
        identityNum,
        mobileNum,
        name,
        accounts: [
          {
            accountNumber: digits(`cur:${identityNum}`, 14),
            type: CURRENT,
            status: '0',
            balance: this.opts.startingBalance ?? 1_000_000,
          },
          {
            accountNumber: digits(`sav:${identityNum}`, 14),
            type: SAVINGS,
            status: '0',
            balance: 500_000,
          },
        ],
      };
      this.customers.set(identityNum, c);
      this.byRegId.set(regId, c);
    }
    return buildReply('RegisterResp', {
      MsgId: msgId,
      Status: existed ? 2 : 0,
      regID: c.regId,
      Accounts: {
        item: c.accounts.map((a) => ({
          AccountNumber: a.accountNumber,
          AccountStatus: a.status,
          AccountType: a.type,
        })),
      },
      Cause: existed ? 'client is already registered' : 'Done successfully',
    });
  }

  private async execute(xml: string, res: ServerResponse): Promise<string | null> {
    const n = parseRoot(xml, 'PaymentReq');
    const msgId = xmlStr(n, 'MsgId');
    const trxId = xmlStr(n, 'TrxId');
    const regId = xmlStr(n, 'RegID');
    const acctNum = xmlStr(n, 'AcctNum');
    const amount = xmlAmount(n, 'Amt');
    const postFee = xmlAmount(n, 'BenficaryFees');
    const reply = (status: number, cause: string, refNum = '') =>
      buildReply('PaymentResp', { MsgId: msgId, Status: status, RefNum: refNum, Cause: cause });

    // Duplicate TrxId: return the original result, never debit twice.
    const dup = this.trx.get(trxId);
    if (dup) return reply(0, 'Duplicate transaction, original result returned', dup.refNum);

    const customer = this.byRegId.get(regId);
    if (!customer) return reply(11, 'Cannot find the registration');
    const acct = customer.accounts.find((a) => a.accountNumber === acctNum);
    if (!acct) return reply(12, 'Account not found for this registration');
    const scenario = amount % 100;
    if (scenario === 52 || acct.status !== '0') return reply(52, 'Account is blocked');
    if (scenario === 51 || acct.balance < amount) return reply(51, 'Insufficient balance');
    if (scenario === 14) {
      await new Promise((r) => setTimeout(r, this.opts.hangMs ?? 15_000));
      res.destroy();
      return null;
    }

    acct.balance -= amount;
    const refNum = digits(`ref:${trxId}`, 19);
    const at = this.now();
    this.trx.set(trxId, { trxId, regId, acctNum, amount, postFee, refNum, state: 'D', at });
    this.statementEntries.push({
      refNum,
      trxId,
      drcr: 'C',
      amount: amount - postFee,
      at,
      narrative: `Swntq payment ${trxId}`,
    });

    if (scenario === 13) {
      await new Promise((r) => setTimeout(r, this.opts.hangMs ?? 15_000));
    }
    if (scenario === 50) {
      res.statusCode = 500;
      return 'Internal Server Error';
    }
    return reply(0, 'Done successfully', refNum);
  }

  private reverse(xml: string): string {
    const n = parseRoot(xml, 'ReverseReq');
    const msgId = xmlStr(n, 'MsgId');
    const regId = xmlStr(n, 'RegID');
    const org = xmlStr(n, 'OrgTransID');
    const reply = (status: number, cause: string) =>
      buildReply('ReverseResp', { MsgId: msgId, Status: status, Cause: cause });
    if (!this.byRegId.has(regId)) return reply(11, 'Cannot find the registration');
    const t = this.trx.get(org);
    if (!t || t.regId !== regId) return reply(15, 'Reference Number not found');
    if (t.state === 'R') return reply(0, 'Already reversed');
    t.state = 'R';
    const acct = this.account(t.acctNum);
    if (acct) acct.balance += t.amount;
    this.statementEntries.push({
      refNum: digits(`rev:${org}`, 19),
      trxId: org,
      drcr: 'D',
      amount: t.amount - t.postFee,
      at: this.now(),
      narrative: `Reversal of ${org}`,
    });
    return reply(0, 'Done successfully');
  }

  private status(xml: string): string {
    const n = parseRoot(xml, 'StatusInqReq');
    const msgId = xmlStr(n, 'MsgId');
    const t = this.trx.get(xmlStr(n, 'TrxId'));
    return buildReply('StatusInqResp', {
      MsgId: msgId,
      Status: 0,
      TrxState: t ? t.state : 'N',
      RefNum: t?.refNum ?? '',
      Amt: t ? toDecimalString(t.amount) : '',
      Cause: t ? 'Found' : 'Not found',
    });
  }

  private balance(xml: string): string {
    const n = parseRoot(xml, 'BalanceInqReq');
    const msgId = xmlStr(n, 'MsgId');
    const c = this.byRegId.get(xmlStr(n, 'RegID'));
    const a = c?.accounts.find((x) => x.accountNumber === xmlStr(n, 'AcctNum'));
    if (!a)
      return buildReply('BalanceInqResp', {
        MsgId: msgId,
        Status: 12,
        AvailBal: '0.00',
        Cause: 'Account not found',
      });
    return buildReply('BalanceInqResp', {
      MsgId: msgId,
      Status: 0,
      AvailBal: toDecimalString(a.balance),
      Cause: 'Done successfully',
    });
  }

  private credit(xml: string): string {
    const n = parseRoot(xml, 'CreditReq');
    const msgId = xmlStr(n, 'MsgId');
    const trxId = xmlStr(n, 'TrxId');
    const acctNum = xmlStr(n, 'AcctNum');
    const amount = xmlAmount(n, 'Amt');
    const dup = this.trx.get(trxId);
    if (dup)
      return buildReply('CreditResp', {
        MsgId: msgId,
        Status: 0,
        RefNum: dup.refNum,
        Cause: 'Duplicate',
      });
    let acct = this.account(acctNum);
    if (!acct) {
      // payout accounts of merchants not registered through Swntq: accept and track
      acct = { accountNumber: acctNum, type: CURRENT, status: '0', balance: 0 };
      this.extraAccounts.set(acctNum, acct);
    }
    if (acct.status !== '0')
      return buildReply('CreditResp', {
        MsgId: msgId,
        Status: 52,
        RefNum: '',
        Cause: 'Account is blocked',
      });
    acct.balance += amount;
    const refNum = digits(`cr:${trxId}`, 19);
    const at = this.now();
    this.trx.set(trxId, { trxId, regId: '', acctNum, amount, postFee: 0, refNum, state: 'D', at });
    this.statementEntries.push({
      refNum,
      trxId,
      drcr: 'D',
      amount,
      at,
      narrative: xmlStr(n, 'Narrative', false),
    });
    return buildReply('CreditResp', {
      MsgId: msgId,
      Status: 0,
      RefNum: refNum,
      Cause: 'Done successfully',
    });
  }

  private statement(xml: string): string {
    const n = parseRoot(xml, 'StatementReq');
    const date = xmlStr(n, 'StmtDate');
    const opening0 = this.opts.transitOpeningBalance ?? 0;
    let opening = opening0;
    for (const e of this.statementEntries) {
      if (cairoDate(e.at) < date) opening += e.drcr === 'C' ? e.amount : -e.amount;
    }
    const lines = this.statementEntries.filter((e) => cairoDate(e.at) === date);
    const closing = lines.reduce((s, e) => s + (e.drcr === 'C' ? e.amount : -e.amount), opening);
    return buildReply('StatementResp', {
      Status: 0,
      StmtDate: date,
      OpeningBal: toDecimalString(Math.max(opening, 0)),
      ClosingBal: toDecimalString(Math.max(closing, 0)),
      Lines: {
        item: lines.map((e) => ({
          RefNum: e.refNum,
          TrxId: e.trxId ?? '',
          DrCr: e.drcr,
          Amt: toDecimalString(e.amount),
          PostedAt: e.at.toISOString(),
          Narrative: e.narrative,
        })),
      },
    });
  }

  // ------------------------------------------------------------ HTTP

  async handle(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const url = new URL(req.url ?? '/', 'http://sim');
    this.calls.push({ path: url.pathname, at: this.now() });
    if (req.method === 'GET' && url.pathname === '/healthz') {
      res.writeHead(200, { 'content-type': 'application/json' }).end('{"ok":true}');
      return;
    }
    if (req.method === 'POST' && url.pathname === '/sim/reset') {
      this.reset();
      res.writeHead(204).end();
      return;
    }
    if (req.method !== 'POST') {
      res.writeHead(405).end();
      return;
    }
    const chunks: Buffer[] = [];
    for await (const c of req) chunks.push(c as Buffer);
    const body = Buffer.concat(chunks).toString('utf8');
    // a small random latency, like a real network
    await new Promise((r) => setTimeout(r, randomInt(0, 5)));
    let reply: string | null;
    try {
      switch (url.pathname) {
        case '/enpo/swntq/register':
          reply = this.register(body);
          break;
        case '/enpo/swntq/payment/execute':
          reply = await this.execute(body, res);
          break;
        case '/enpo/swntq/payment/reverse':
          reply = this.reverse(body);
          break;
        case '/enpo/swntq/payment/status':
          reply = this.status(body);
          break;
        case '/enpo/swntq/account/balance':
          reply = this.balance(body);
          break;
        case '/enpo/swntq/payment/credit':
          reply = this.credit(body);
          break;
        case '/enpo/swntq/statement':
          reply = this.statement(body);
          break;
        default:
          res.writeHead(404).end();
          return;
      }
    } catch (e) {
      res
        .writeHead(400, { 'content-type': 'text/plain' })
        .end(`bad request: ${(e as Error).message}`);
      return;
    }
    if (reply === null || res.destroyed) return;
    if (!res.headersSent) {
      res.setHeader(
        'content-type',
        res.statusCode >= 400 ? 'text/plain' : 'application/xml; charset=utf-8',
      );
    }
    res.end(reply);
  }

  listen(port = 0, host = '127.0.0.1'): Promise<string> {
    this.server = createServer((req, res) => {
      this.handle(req, res).catch((e) => {
        if (!res.headersSent) res.writeHead(500).end(String(e));
      });
    });
    return new Promise((resolve) => {
      this.server!.listen(port, host, () => {
        const addr = this.server!.address();
        const p = typeof addr === 'object' && addr ? addr.port : port;
        resolve(`http://${host}:${p}`);
      });
    });
  }

  close(): Promise<void> {
    return new Promise((resolve) => {
      if (!this.server) return resolve();
      this.server.closeAllConnections();
      this.server.close(() => resolve());
    });
  }
}
