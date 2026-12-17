/**
 * XML messages of the Egypt Post API. Element names follow Post's test
 * collection exactly (including its spelling, e.g. BenficaryFees). Messages
 * marked EXTENSION do not exist at Post yet; they are Swntq's proposal and are
 * served only by the simulator.
 */
import { XMLBuilder, XMLParser } from 'fast-xml-parser';
import { parseEgp, toDecimalString, type Piastres } from '@swntq/money';
import type {
  AccountKind,
  BalanceInquiryRequest,
  CreditRequest,
  ExecuteRequest,
  PostAccount,
  RegisterRequest,
  ReverseRequest,
  StatementLine,
  StatementRequest,
  StatusInquiryRequest,
} from './types.js';

const builder = new XMLBuilder({ format: true, suppressEmptyNode: false, processEntities: true });
const parser = new XMLParser({
  parseTagValue: false, // keep every value a string: regID and RefNum exceed 2^53
  ignoreAttributes: true,
  trimValues: true,
  isArray: (name) => name === 'item',
});

const DECL = '<?xml version="1.0" encoding="UTF-8"?>\n';

function doc(root: string, body: Record<string, unknown>): string {
  return DECL + builder.build({ [root]: body });
}

export const encode = {
  register: (r: RegisterRequest) =>
    doc('RegisterReq', {
      MsgId: r.msgId,
      IdentityNum: r.identityNum,
      MobileNum: r.mobileNum,
      CustomerName: r.customerName,
      CustomerType: r.customerType,
    }),
  execute: (r: ExecuteRequest) =>
    doc('PaymentReq', {
      MsgId: r.msgId,
      TrxId: r.trxId,
      RegID: r.regId,
      AcctNum: r.acctNum,
      TrnsCode: r.trnsCode,
      OperationCode: r.operationCode,
      Amt: toDecimalString(r.amount),
      BenficaryFees: toDecimalString(r.beneficiaryFees),
      CompanyFees: toDecimalString(r.companyFees),
    }),
  reverse: (r: ReverseRequest) =>
    doc('ReverseReq', { MsgId: r.msgId, RegID: r.regId, OrgTransID: r.orgTransId }),
  // EXTENSIONS (simulator only until Post offers them)
  statusInquiry: (r: StatusInquiryRequest) =>
    doc('StatusInqReq', { MsgId: r.msgId, TrxId: r.trxId }),
  balanceInquiry: (r: BalanceInquiryRequest) =>
    doc('BalanceInqReq', { MsgId: r.msgId, RegID: r.regId, AcctNum: r.acctNum }),
  credit: (r: CreditRequest) =>
    doc('CreditReq', {
      MsgId: r.msgId,
      TrxId: r.trxId,
      AcctNum: r.acctNum,
      Amt: toDecimalString(r.amount),
      Narrative: r.narrative,
    }),
  statement: (r: StatementRequest) => doc('StatementReq', { StmtDate: r.date }),
};

export class XmlError extends Error {
  override name = 'XmlError';
}

type Node = Record<string, unknown>;

export function parseRoot(xml: string, root: string): Node {
  let parsed: Node;
  try {
    parsed = parser.parse(xml) as Node;
  } catch (e) {
    throw new XmlError(`unreadable XML: ${(e as Error).message}`);
  }
  const node = parsed[root];
  if (!node || typeof node !== 'object') throw new XmlError(`expected <${root}> in reply`);
  return node as Node;
}

export function str(node: Node, key: string, required = true): string {
  const v = node[key];
  if (v === undefined || v === null || v === '') {
    if (required) throw new XmlError(`missing <${key}>`);
    return '';
  }
  if (typeof v !== 'string') throw new XmlError(`<${key}> is not a simple value`);
  return v;
}

export function int(node: Node, key: string): number {
  const s = str(node, key);
  if (!/^-?\d+$/.test(s)) throw new XmlError(`<${key}> is not an integer: ${s}`);
  return Number(s);
}

export function amount(node: Node, key: string): Piastres {
  try {
    return parseEgp(str(node, key));
  } catch (e) {
    throw new XmlError(`<${key}>: ${(e as Error).message}`);
  }
}

export function items(node: Node, key: string): Node[] {
  const container = node[key];
  if (!container || typeof container !== 'object') return [];
  const list = (container as Node).item;
  return Array.isArray(list) ? (list as Node[]) : [];
}

/** Post's AccountType is free Arabic text ("جارى بدون عائد", "توفير"). */
export function accountKind(accountType: string): AccountKind {
  const t = accountType.replace(/ى/g, 'ي');
  if (t.includes('جاري') || /current/i.test(t)) return 'current';
  if (t.includes('توفير') || /saving/i.test(t)) return 'savings';
  return 'unknown';
}

export function toAccount(n: Node): PostAccount {
  const accountType = str(n, 'AccountType', false);
  const accountStatus = str(n, 'AccountStatus');
  const kind = accountKind(accountType);
  return {
    accountNumber: str(n, 'AccountNumber'),
    accountStatus,
    accountType,
    kind,
    eligible: kind === 'current' && accountStatus === '0',
  };
}

export function toStatementLine(n: Node): StatementLine {
  const drcr = str(n, 'DrCr');
  if (drcr !== 'C' && drcr !== 'D') throw new XmlError(`<DrCr> must be C or D, got ${drcr}`);
  return {
    refNum: str(n, 'RefNum'),
    trxId: str(n, 'TrxId', false) || null,
    direction: drcr === 'C' ? 'credit' : 'debit',
    amount: amount(n, 'Amt'),
    postedAt: str(n, 'PostedAt'),
    narrative: str(n, 'Narrative', false),
  };
}

/** Build any reply document (used by the simulator). */
export function buildReply(root: string, body: Record<string, unknown>): string {
  return doc(root, body);
}

export { parser as xmlParser };
