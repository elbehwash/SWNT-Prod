/**
 * Customers: phone sign-in with a one-time code, PIN, and linking Egypt Post
 * accounts through Post's register call. KYC (ID scan, liveness) and Post's
 * debit-mandate consent are not in this increment.
 */
import { randomUUID } from 'node:crypto';
import type { Pool } from '@swntq/db';
import { withTransaction } from '@swntq/db';
import { PostError, type EgyptPostGateway, type PostAccount } from '@swntq/egypt-post';
import { SignJWT, jwtVerify } from 'jose';
import type { Config } from './config.js';
import {
  FieldCrypto,
  hashSecret,
  last4,
  newOtp,
  normalizeEgyptianMobile,
  verifySecret,
} from './crypto.js';
import { AppError } from './errors.js';
import { postErrorToApp } from './post-errors.js';

export interface SmsSender {
  send(phone: string, text: string): Promise<void>;
}

/** Development sender: logs that a code was sent, never the code itself. */
export class LogSmsSender implements SmsSender {
  async send(phone: string): Promise<void> {
    console.log(
      JSON.stringify({
        level: 'info',
        msg: 'sms queued (dev sender)',
        to: `***${phone.slice(-3)}`,
      }),
    );
  }
}

export interface LinkedAccountView {
  id: string;
  last4: string;
  account_type: string;
  kind: string;
  eligible: boolean;
  is_default: boolean;
  post_status: string;
  balance: number | null;
  balance_status: 'available' | 'not_offered_by_post' | 'unavailable' | 'not_requested';
}

const OTP_TTL_MS = 3 * 60_000;
const OTP_MAX_ATTEMPTS = 3;

export class CustomersService {
  private readonly jwtKey: Uint8Array;

  constructor(
    private readonly pool: Pool,
    private readonly post: EgyptPostGateway,
    private readonly crypto: FieldCrypto,
    private readonly sms: SmsSender,
    private readonly config: Config,
  ) {
    this.jwtKey = new TextEncoder().encode(config.JWT_SECRET);
  }

  private phone(input: string): { phone: string; hash: string } {
    const phone = normalizeEgyptianMobile(input);
    if (!phone) throw new AppError('validation_failed', 'not a valid Egyptian mobile number');
    return { phone, hash: this.crypto.lookupHash('phone', phone) };
  }

  phoneHash(input: string): string {
    return this.phone(input).hash;
  }

  async startOtp(phoneInput: string): Promise<{ expires_in: number; dev_code?: string }> {
    const { phone, hash } = this.phone(phoneInput);
    const recent = await this.pool.query(
      `SELECT count(*)::int AS n FROM payments.otp_challenges
        WHERE phone_hash = $1 AND created_at > now() - interval '10 minutes'`,
      [hash],
    );
    if ((recent.rows[0] as { n: number }).n >= 5)
      throw new AppError('limit_exceeded', 'too many codes requested; try again later');
    const code = newOtp();
    await this.pool.query(
      `INSERT INTO payments.otp_challenges (phone_hash, code_hash, expires_at) VALUES ($1, $2, $3)`,
      [hash, await hashSecret(code), new Date(Date.now() + OTP_TTL_MS)],
    );
    await this.sms.send(phone, `Swntq code: ${code} / رمز سونتك: ${code}`);
    return {
      expires_in: OTP_TTL_MS / 1000,
      ...(this.config.OTP_DEV_ECHO ? { dev_code: code } : {}),
    };
  }

  async verifyOtp(
    phoneInput: string,
    code: string,
  ): Promise<{ token: string; customer_id: string; is_new: boolean; has_pin: boolean }> {
    const { phone, hash } = this.phone(phoneInput);
    const r = await this.pool.query<{ id: string; code_hash: string; attempts: number }>(
      `SELECT id, code_hash, attempts FROM payments.otp_challenges
        WHERE phone_hash = $1 AND consumed_at IS NULL AND expires_at > now()
        ORDER BY created_at DESC LIMIT 1`,
      [hash],
    );
    const ch = r.rows[0];
    if (!ch || ch.attempts >= OTP_MAX_ATTEMPTS) throw new AppError('otp_invalid');
    if (!(await verifySecret(code, ch.code_hash))) {
      await this.pool.query(
        'UPDATE payments.otp_challenges SET attempts = attempts + 1 WHERE id = $1',
        [ch.id],
      );
      throw new AppError('otp_invalid');
    }
    const consumed = await this.pool.query(
      'UPDATE payments.otp_challenges SET consumed_at = now() WHERE id = $1 AND consumed_at IS NULL',
      [ch.id],
    );
    if (!consumed.rowCount) throw new AppError('otp_invalid');

    const ins = await this.pool.query<{ id: string; pin_hash: string | null; inserted: boolean }>(
      `INSERT INTO payments.customers (phone_hash, phone_enc) VALUES ($1, $2)
       ON CONFLICT (phone_hash) DO UPDATE SET phone_hash = EXCLUDED.phone_hash
       RETURNING id, pin_hash, (xmax = 0) AS inserted`,
      [hash, this.crypto.encrypt(phone)],
    );
    const c = ins.rows[0]!;
    const token = await new SignJWT({ typ: 'customer' })
      .setProtectedHeader({ alg: 'HS256' })
      .setSubject(c.id)
      .setIssuedAt()
      .setExpirationTime('30m')
      .setIssuer('swntq')
      .sign(this.jwtKey);
    return { token, customer_id: c.id, is_new: c.inserted, has_pin: !!c.pin_hash };
  }

  async authenticate(token: string): Promise<string> {
    try {
      const { payload } = await jwtVerify(token, this.jwtKey, {
        issuer: 'swntq',
        algorithms: ['HS256'],
      });
      if (payload.typ !== 'customer' || !payload.sub) throw new Error('wrong token type');
      return payload.sub;
    } catch {
      throw new AppError('unauthorized', 'session expired or invalid');
    }
  }

  async setPin(customerId: string, pin: string, currentPin?: string): Promise<void> {
    if (!/^\d{6}$/.test(pin) || /^(\d)\1{5}$/.test(pin) || pin === '123456' || pin === '654321') {
      throw new AppError('validation_failed', 'PIN must be 6 digits and not trivial');
    }
    const r = await this.pool.query<{ pin_hash: string | null }>(
      'SELECT pin_hash FROM payments.customers WHERE id = $1',
      [customerId],
    );
    const existing = r.rows[0]?.pin_hash;
    if (existing && !(currentPin && (await verifySecret(currentPin, existing)))) {
      throw new AppError('pin_invalid', 'current PIN is needed to change it');
    }
    await this.pool.query('UPDATE payments.customers SET pin_hash = $2 WHERE id = $1', [
      customerId,
      await hashSecret(pin),
    ]);
  }

  async verifyPin(customerId: string, pin: string | undefined): Promise<void> {
    const r = await this.pool.query<{ pin_hash: string | null; status: string }>(
      'SELECT pin_hash, status FROM payments.customers WHERE id = $1',
      [customerId],
    );
    const c = r.rows[0];
    if (!c || c.status !== 'active') throw new AppError('forbidden', 'customer is not active');
    if (!c.pin_hash) throw new AppError('pin_required');
    if (!pin || !(await verifySecret(pin, c.pin_hash))) throw new AppError('pin_invalid');
  }

  /**
   * Link (or refresh) the customer's Egypt Post accounts. Post's register call
   * returns every account for the national ID; only active current accounts
   * become eligible. The first eligible account becomes the default.
   */
  async linkPostAccounts(
    customerId: string,
    input: { national_id: string; full_name: string },
  ): Promise<LinkedAccountView[]> {
    if (!/^[23]\d{13}$/.test(input.national_id))
      throw new AppError('validation_failed', 'national_id must be 14 digits');
    const nidHash = this.crypto.lookupHash('nid', input.national_id);
    const cust = await this.pool.query<{ phone_enc: string; national_id_hash: string | null }>(
      'SELECT phone_enc, national_id_hash FROM payments.customers WHERE id = $1',
      [customerId],
    );
    const c = cust.rows[0];
    if (!c) throw new AppError('not_found', 'customer not found');
    if (c.national_id_hash && c.national_id_hash !== nidHash) {
      throw new AppError('forbidden', 'this profile is already linked to another national ID');
    }
    const other = await this.pool.query(
      'SELECT 1 FROM payments.customers WHERE national_id_hash = $1 AND id <> $2',
      [nidHash, customerId],
    );
    if (other.rowCount)
      throw new AppError('forbidden', 'this national ID is linked to another Swntq profile');

    let result;
    try {
      result = await this.post.register({
        msgId: randomUUID(),
        identityNum: input.national_id,
        mobileNum: this.crypto.decrypt(c.phone_enc),
        customerName: input.full_name,
        customerType: 'I',
      });
    } catch (e) {
      if (e instanceof PostError) throw postErrorToApp(e);
      throw e;
    }
    if (!result.ok || !result.regId) {
      throw new AppError(
        'post_registration_failed',
        `Egypt Post status ${result.status}: ${result.cause}`,
      );
    }

    await withTransaction(this.pool, async (tx) => {
      await tx.query(
        `UPDATE payments.customers SET national_id_hash = $2, national_id_enc = $3, post_reg_id_enc = $4, full_name = $5
          WHERE id = $1`,
        [
          customerId,
          nidHash,
          this.crypto.encrypt(input.national_id),
          this.crypto.encrypt(result.regId!),
          input.full_name,
        ],
      );
      for (const a of result.accounts) await this.upsertAccount(tx, customerId, a);
      // hide accounts Post no longer returns
      const seen = result.accounts.map((a) => this.crypto.lookupHash('acct', a.accountNumber));
      await tx.query(
        `UPDATE payments.linked_accounts SET removed_at = now(), is_default = false
          WHERE customer_id = $1 AND removed_at IS NULL AND NOT (account_number_hash = ANY($2))`,
        [customerId, seen],
      );
      const hasDefault = await tx.query(
        'SELECT 1 FROM payments.linked_accounts WHERE customer_id = $1 AND is_default AND eligible AND removed_at IS NULL',
        [customerId],
      );
      if (!hasDefault.rowCount) {
        await tx.query(
          'UPDATE payments.linked_accounts SET is_default = false WHERE customer_id = $1',
          [customerId],
        );
        await tx.query(
          `UPDATE payments.linked_accounts SET is_default = true
            WHERE id = (SELECT id FROM payments.linked_accounts
                         WHERE customer_id = $1 AND eligible AND removed_at IS NULL
                         ORDER BY linked_at, id LIMIT 1)`,
          [customerId],
        );
      }
    });
    return this.listAccounts(customerId, false);
  }

  private async upsertAccount(tx: { query: Pool['query'] }, customerId: string, a: PostAccount) {
    await tx.query(
      `INSERT INTO payments.linked_accounts
         (customer_id, account_number_hash, account_number_enc, last4, account_type_raw, kind, post_status, eligible)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
       ON CONFLICT (customer_id, account_number_hash) DO UPDATE
         SET account_type_raw = EXCLUDED.account_type_raw, kind = EXCLUDED.kind,
             post_status = EXCLUDED.post_status, eligible = EXCLUDED.eligible, removed_at = NULL,
             is_default = payments.linked_accounts.is_default AND EXCLUDED.eligible`,
      [
        customerId,
        this.crypto.lookupHash('acct', a.accountNumber),
        this.crypto.encrypt(a.accountNumber),
        last4(a.accountNumber),
        a.accountType,
        a.kind,
        a.accountStatus,
        a.eligible,
      ],
    );
  }

  async listAccounts(customerId: string, withBalances = true): Promise<LinkedAccountView[]> {
    const r = await this.pool.query<{
      id: string;
      last4: string;
      account_type_raw: string;
      kind: string;
      eligible: boolean;
      is_default: boolean;
      post_status: string;
      account_number_enc: string;
    }>(
      `SELECT id, last4, account_type_raw, kind, eligible, is_default, post_status, account_number_enc
         FROM payments.linked_accounts WHERE customer_id = $1 AND removed_at IS NULL
        ORDER BY is_default DESC, linked_at, id`,
      [customerId],
    );
    const canBalance = withBalances && this.post.capabilities().balanceInquiry;
    const regId = canBalance ? await this.regId(customerId) : null;
    const out: LinkedAccountView[] = [];
    for (const a of r.rows) {
      let balance: number | null = null;
      let balance_status: LinkedAccountView['balance_status'] = !withBalances
        ? 'not_requested'
        : canBalance
          ? 'unavailable'
          : 'not_offered_by_post';
      if (canBalance && regId && a.eligible) {
        try {
          balance = (
            await this.post.balanceInquiry({
              msgId: randomUUID(),
              regId,
              acctNum: this.crypto.decrypt(a.account_number_enc),
            })
          ).available;
          balance_status = 'available';
        } catch {
          balance_status = 'unavailable';
        }
      }
      out.push({
        id: a.id,
        last4: a.last4,
        account_type: a.account_type_raw,
        kind: a.kind,
        eligible: a.eligible,
        is_default: a.is_default,
        post_status: a.post_status,
        balance,
        balance_status,
      });
    }
    return out;
  }

  async setDefault(customerId: string, accountId: string): Promise<void> {
    await withTransaction(this.pool, async (tx) => {
      const a = await tx.query(
        'SELECT eligible FROM payments.linked_accounts WHERE id = $1 AND customer_id = $2 AND removed_at IS NULL',
        [accountId, customerId],
      );
      if (!a.rowCount) throw new AppError('not_found', 'account not found');
      if (!(a.rows[0] as { eligible: boolean }).eligible)
        throw new AppError('account_not_eligible');
      await tx.query(
        'UPDATE payments.linked_accounts SET is_default = false WHERE customer_id = $1',
        [customerId],
      );
      await tx.query('UPDATE payments.linked_accounts SET is_default = true WHERE id = $1', [
        accountId,
      ]);
    });
  }

  async regId(customerId: string): Promise<string | null> {
    const r = await this.pool.query<{ post_reg_id_enc: string | null }>(
      'SELECT post_reg_id_enc FROM payments.customers WHERE id = $1',
      [customerId],
    );
    const enc = r.rows[0]?.post_reg_id_enc;
    return enc ? this.crypto.decrypt(enc) : null;
  }
}
