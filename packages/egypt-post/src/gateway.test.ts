/** Contract tests: the real XML client against the simulator over HTTP. */
import { randomUUID } from 'node:crypto';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';
import { PostSimulator } from '@swntq/post-simulator';
import {
  accountKind,
  CircuitBreaker,
  CircuitOpenError,
  encode,
  HttpEgyptPostGateway,
  PostOperationUnavailableError,
  PostOutcomeUnknownError,
  PostUnavailableError,
} from './index.js';

const sim = new PostSimulator({ hangMs: 400 });
let url: string;
let gw: HttpEgyptPostGateway;

beforeAll(async () => {
  url = await sim.listen();
  gw = new HttpEgyptPostGateway({
    baseUrl: url,
    timeoutMs: 200,
    extensionsEnabled: true,
    circuitBreaker: false,
  });
});
afterAll(async () => {
  await gw.close();
  await sim.close();
});
beforeEach(() => sim.reset());

const NID = '29001011234567';
async function registered() {
  const r = await gw.register({
    msgId: randomUUID(),
    identityNum: NID,
    mobileNum: '01000000000',
    customerName: 'عميل تجريبي',
    customerType: 'I',
  });
  const current = r.accounts.find((a) => a.kind === 'current')!;
  return { regId: r.regId!, acct: current.accountNumber };
}
const pay = (regId: string, acct: string, amount: number, trxId = randomUUID()) =>
  gw.execute({
    msgId: randomUUID(),
    trxId,
    regId,
    acctNum: acct,
    trnsCode: 'C',
    operationCode: 'P',
    amount,
    beneficiaryFees: 600,
    companyFees: 570,
  });

describe('XML encoding', () => {
  it('uses Post element names and two-decimal amounts', () => {
    const xml = encode.execute({
      msgId: 'm',
      trxId: 't',
      regId: '1',
      acctNum: '2',
      trnsCode: 'C',
      operationCode: 'P',
      amount: 50600,
      beneficiaryFees: 600,
      companyFees: 570,
    });
    expect(xml).toContain('<PaymentReq>');
    expect(xml).toContain('<Amt>506.00</Amt>');
    expect(xml).toContain('<BenficaryFees>6.00</BenficaryFees>');
    expect(xml).toContain('<CompanyFees>5.70</CompanyFees>');
  });
  it('escapes special characters in names', () => {
    expect(
      encode.register({
        msgId: 'm',
        identityNum: '1',
        mobileNum: '2',
        customerName: 'A & <B>',
        customerType: 'I',
      }),
    ).toContain('A &amp; &lt;B&gt;');
  });
  it('classifies Post account types', () => {
    expect(accountKind('جارى بدون عائد')).toBe('current');
    expect(accountKind('جاري')).toBe('current');
    expect(accountKind('توفير')).toBe('savings');
    expect(accountKind('وديعة')).toBe('unknown');
  });
});

describe('register', () => {
  it('returns regID as a string and only active current accounts are eligible', async () => {
    const r = await gw.register({
      msgId: randomUUID(),
      identityNum: NID,
      mobileNum: '01000000000',
      customerName: 'x',
      customerType: 'I',
    });
    expect(r.ok).toBe(true);
    expect(r.status).toBe(0);
    expect(r.regId).toMatch(/^\d{16}$/);
    expect(r.accounts.map((a) => [a.kind, a.eligible])).toEqual([
      ['current', true],
      ['savings', false],
    ]);
  });
  it('status 2 (already registered) still returns the accounts', async () => {
    await registered();
    const r = await gw.register({
      msgId: randomUUID(),
      identityNum: NID,
      mobileNum: '01000000000',
      customerName: 'x',
      customerType: 'I',
    });
    expect(r.status).toBe(2);
    expect(r.ok).toBe(true);
    expect(r.accounts).toHaveLength(2);
  });
});

describe('execute', () => {
  it('debits and returns RefNum; the same TrxId never debits twice', async () => {
    const { regId, acct } = await registered();
    const trxId = randomUUID();
    const a = await pay(regId, acct, 50600, trxId);
    expect(a.outcome).toBe('succeeded');
    expect(a.refNum).toMatch(/^\d{19}$/);
    const b = await pay(regId, acct, 50600, trxId);
    expect(b.refNum).toBe(a.refNum);
    expect(sim.account(acct)!.balance).toBe(1_000_000 - 50600);
  });
  it('maps rejections', async () => {
    const { regId, acct } = await registered();
    expect((await pay(regId, acct, 10051)).outcome).toBe('rejected');
    expect((await pay(regId, acct, 10052)).status).toBe(52);
    expect((await pay('0000000000000000', acct, 10000)).status).toBe(11);
    sim.setBalance(acct, 100);
    expect((await pay(regId, acct, 10000)).status).toBe(51);
  });
  it('a timeout is an unknown outcome, even though Post debited (scenario .13)', async () => {
    const { regId, acct } = await registered();
    const trxId = randomUUID();
    await expect(pay(regId, acct, 10013, trxId)).rejects.toBeInstanceOf(PostOutcomeUnknownError);
    await new Promise((r) => setTimeout(r, 450));
    expect(sim.transaction(trxId)?.state).toBe('D');
    expect((await gw.statusInquiry({ msgId: randomUUID(), trxId })).state).toBe('done');
  });
  it('no reply and nothing debited (scenario .14)', async () => {
    const { regId, acct } = await registered();
    const trxId = randomUUID();
    await expect(pay(regId, acct, 10014, trxId)).rejects.toBeInstanceOf(PostOutcomeUnknownError);
    expect((await gw.statusInquiry({ msgId: randomUUID(), trxId })).state).toBe('not_done');
  });
  it('HTTP 500 after debit is an unknown outcome (scenario .50)', async () => {
    const { regId, acct } = await registered();
    await expect(pay(regId, acct, 10050)).rejects.toBeInstanceOf(PostOutcomeUnknownError);
  });
});

describe('reverse', () => {
  it('reverses once and maps statuses 11 and 15', async () => {
    const { regId, acct } = await registered();
    const trxId = randomUUID();
    await pay(regId, acct, 20000, trxId);
    expect((await gw.reverse({ msgId: randomUUID(), regId, orgTransId: trxId })).outcome).toBe(
      'reversed',
    );
    expect(sim.account(acct)!.balance).toBe(1_000_000);
    expect(
      (await gw.reverse({ msgId: randomUUID(), regId, orgTransId: randomUUID() })).outcome,
    ).toBe('reference_not_found');
    expect(
      (await gw.reverse({ msgId: randomUUID(), regId: '1111111111111111', orgTransId: trxId }))
        .outcome,
    ).toBe('registration_not_found');
    expect((await gw.statusInquiry({ msgId: randomUUID(), trxId })).state).toBe('reversed');
  });
});

describe('pending operations', () => {
  it('balance, credit and statement work against the simulator', async () => {
    const { regId, acct } = await registered();
    expect((await gw.balanceInquiry({ msgId: randomUUID(), regId, acctNum: acct })).available).toBe(
      1_000_000,
    );
    const trxId = randomUUID();
    await pay(regId, acct, 50600, trxId);
    const cr = await gw.credit({
      msgId: randomUUID(),
      trxId: randomUUID(),
      acctNum: '99990000000001',
      amount: 49430,
      narrative: 'payout',
    });
    expect(cr.outcome).toBe('succeeded');
    const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'Africa/Cairo' }).format(new Date());
    const st = await gw.statement({ date: today });
    expect(st.lines.map((l) => [l.direction, l.amount, l.trxId === trxId || null])).toEqual([
      ['credit', 50000, true],
      ['debit', 49430, null],
    ]);
    expect(st.closingBalance - st.openingBalance).toBe(570);
  });
  it('are refused by a gateway pointed at real Post (extensions disabled)', async () => {
    const real = new HttpEgyptPostGateway({ baseUrl: url, circuitBreaker: false });
    expect(real.capabilities().statusInquiry).toBe(false);
    await expect(real.statusInquiry({ msgId: 'm', trxId: 't' })).rejects.toBeInstanceOf(
      PostOperationUnavailableError,
    );
    await expect(real.statement({ date: '2027-01-01' })).rejects.toBeInstanceOf(
      PostOperationUnavailableError,
    );
    await real.close();
  });
});

async function closedPortUrl(): Promise<string> {
  const { createServer } = await import('node:net');
  const srv = createServer();
  await new Promise<void>((r) => srv.listen(0, '127.0.0.1', () => r()));
  const port = (srv.address() as { port: number }).port;
  await new Promise((r) => srv.close(r));
  return `http://127.0.0.1:${port}`;
}

describe('network failures', () => {
  it('connection refused is "unavailable" (safe to fail), not "unknown"', async () => {
    const dead = new HttpEgyptPostGateway({
      baseUrl: await closedPortUrl(),
      circuitBreaker: false,
    });
    await expect(
      dead.register({
        msgId: 'm',
        identityNum: NID,
        mobileNum: '0',
        customerName: 'x',
        customerType: 'I',
      }),
    ).rejects.toBeInstanceOf(PostUnavailableError);
    await dead.close();
  });
  it('an open circuit fails fast as unavailable', async () => {
    const dead = new HttpEgyptPostGateway({
      baseUrl: await closedPortUrl(),
      circuitBreaker: {
        windowMs: 60_000,
        minCalls: 2,
        failureRate: 0.2,
        openMs: 60_000,
        halfOpenMaxCalls: 1,
      },
    });
    const call = () =>
      dead.register({
        msgId: 'm',
        identityNum: NID,
        mobileNum: '0',
        customerName: 'x',
        customerType: 'I',
      });
    await expect(call()).rejects.toBeInstanceOf(PostUnavailableError);
    await expect(call()).rejects.toBeInstanceOf(PostUnavailableError);
    await expect(call()).rejects.toThrow(/circuit is open/);
    await dead.close();
  });
});

describe('circuit breaker', () => {
  it('opens on failure rate, half-opens after openMs, closes on a good trial call', async () => {
    let t = 0;
    const cb = new CircuitBreaker({
      windowMs: 1000,
      minCalls: 4,
      failureRate: 0.5,
      openMs: 100,
      halfOpenMaxCalls: 1,
      now: () => t,
    });
    const ok = () => cb.run(async () => 'ok');
    const bad = () =>
      cb.run(async () => {
        throw new Error('x');
      });
    await ok();
    await bad().catch(() => {});
    await bad().catch(() => {});
    expect(cb.state).toBe('closed'); // 3 calls < minCalls
    await bad().catch(() => {});
    expect(cb.state).toBe('open'); // 3/4 failed
    await expect(ok()).rejects.toBeInstanceOf(CircuitOpenError);
    t = 150;
    expect(cb.state).toBe('half_open');
    await ok();
    expect(cb.state).toBe('closed');
  });
  it('a failed trial call reopens it', async () => {
    let t = 0;
    const cb = new CircuitBreaker({
      windowMs: 1000,
      minCalls: 1,
      failureRate: 0,
      openMs: 100,
      halfOpenMaxCalls: 1,
      now: () => t,
    });
    await cb
      .run(async () => {
        throw new Error('x');
      })
      .catch(() => {});
    t = 150;
    await cb
      .run(async () => {
        throw new Error('x');
      })
      .catch(() => {});
    expect(cb.state).toBe('open');
  });
});
