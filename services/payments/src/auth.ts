import { Inject, Injectable, type CanActivate, type ExecutionContext } from '@nestjs/common';
import type { Request } from 'express';
import type { Pool } from '@swntq/db';
import { safeEqual, sha256 } from './crypto.js';
import type { CustomersService } from './customers.service.js';
import { AppError } from './errors.js';
import type { Merchant } from './payments.service.js';
import { ADMIN_KEYS, CUSTOMERS, POOL } from './tokens.js';

export type AuthedRequest = Request & {
  merchant?: Merchant;
  customerId?: string;
  adminName?: string;
};

function bearer(req: Request): string {
  const h = req.header('authorization') ?? '';
  const m = /^Bearer\s+(\S+)$/i.exec(h);
  if (!m) throw new AppError('unauthorized');
  return m[1]!;
}

/** Merchant API key (sk_live_...), stored as a SHA-256 hash. */
@Injectable()
export class MerchantGuard implements CanActivate {
  constructor(@Inject(POOL) private readonly pool: Pool) {}
  async canActivate(ctx: ExecutionContext): Promise<boolean> {
    const req = ctx.switchToHttp().getRequest<AuthedRequest>();
    const key = bearer(req);
    if (!key.startsWith('sk_')) throw new AppError('unauthorized');
    const r = await this.pool.query<Merchant>(
      'SELECT id, name, name_ar, category, plan_id, status FROM payments.merchants WHERE api_key_hash = $1',
      [sha256(key)],
    );
    if (!r.rows[0]) throw new AppError('unauthorized');
    req.merchant = r.rows[0];
    return true;
  }
}

/** Customer session token from phone + one-time code sign-in. */
@Injectable()
export class CustomerGuard implements CanActivate {
  constructor(@Inject(CUSTOMERS) private readonly customers: CustomersService) {}
  async canActivate(ctx: ExecutionContext): Promise<boolean> {
    const req = ctx.switchToHttp().getRequest<AuthedRequest>();
    req.customerId = await this.customers.authenticate(bearer(req));
    return true;
  }
}

/** Back-office staff keys (Keycloak with roles replaces this in a later increment). */
@Injectable()
export class AdminGuard implements CanActivate {
  constructor(@Inject(ADMIN_KEYS) private readonly keys: Map<string, string>) {}
  canActivate(ctx: ExecutionContext): boolean {
    const req = ctx.switchToHttp().getRequest<AuthedRequest>();
    const key = bearer(req);
    for (const [k, name] of this.keys) {
      if (safeEqual(k, key)) {
        req.adminName = name;
        return true;
      }
    }
    throw new AppError('unauthorized');
  }
}
