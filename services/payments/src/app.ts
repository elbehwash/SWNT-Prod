import 'reflect-metadata';
import {
  Module,
  type DynamicModule,
  type INestApplication,
  type OnApplicationShutdown,
  Inject,
} from '@nestjs/common';
import { NestFactory } from '@nestjs/core';
import type { Pool } from '@swntq/db';
import type { EgyptPostGateway } from '@swntq/egypt-post';
import { Ledger } from '@swntq/ledger';
import { AdminService } from './admin.service.js';
import { AdminGuard, CustomerGuard, MerchantGuard } from './auth.js';
import { parseAdminKeys, type Config } from './config.js';
import {
  AdminController,
  CustomerAuthController,
  CustomerController,
  HealthController,
  MerchantPaymentsController,
} from './controllers.js';
import { FieldCrypto } from './crypto.js';
import { CustomersService, LogSmsSender, type SmsSender } from './customers.service.js';
import { ProblemFilter } from './errors.js';
import { IdempotencyStore } from './idempotency.js';
import { OperationsService } from './operations.service.js';
import { PaymentsService } from './payments.service.js';
import * as T from './tokens.js';

export interface AppDeps {
  config: Config;
  pool: Pool;
  post: EgyptPostGateway;
  sms?: SmsSender;
  now?: () => Date;
}

class Background implements OnApplicationShutdown {
  private timer: NodeJS.Timeout | null = null;
  constructor(
    @Inject(T.PAYMENTS) payments: PaymentsService,
    @Inject(T.IDEMPOTENCY) idem: IdempotencyStore,
    @Inject(T.CONFIG) config: Config,
  ) {
    if (config.RESOLVER_INTERVAL_MS > 0) {
      let running = false;
      this.timer = setInterval(() => {
        if (running) return;
        running = true;
        Promise.all([payments.resolveUnknown(), payments.expireStale(), idem.purgeOlderThan(7)])
          .catch((e) =>
            console.error(
              JSON.stringify({ level: 'error', msg: 'background job failed', error: String(e) }),
            ),
          )
          .finally(() => (running = false));
      }, config.RESOLVER_INTERVAL_MS);
      this.timer.unref();
    }
  }
  onApplicationShutdown() {
    if (this.timer) clearInterval(this.timer);
  }
}

@Module({})
export class PaymentsModule {
  static register(deps: AppDeps): DynamicModule {
    const crypto = new FieldCrypto(deps.config.DATA_KEY, deps.config.HASH_KEY);
    const ledger = new Ledger(deps.pool);
    const customers = new CustomersService(
      deps.pool,
      deps.post,
      crypto,
      deps.sms ?? new LogSmsSender(),
      deps.config,
    );
    const payments = new PaymentsService(
      deps.pool,
      ledger,
      deps.post,
      customers,
      crypto,
      deps.config,
      deps.now,
    );
    return {
      module: PaymentsModule,
      controllers: [
        HealthController,
        MerchantPaymentsController,
        CustomerAuthController,
        CustomerController,
        AdminController,
      ],
      providers: [
        { provide: T.CONFIG, useValue: deps.config },
        { provide: T.POOL, useValue: deps.pool },
        { provide: T.POST_GATEWAY, useValue: deps.post },
        { provide: T.CRYPTO, useValue: crypto },
        { provide: T.LEDGER, useValue: ledger },
        { provide: T.CUSTOMERS, useValue: customers },
        { provide: T.PAYMENTS, useValue: payments },
        {
          provide: T.OPERATIONS,
          useValue: new OperationsService(deps.pool, ledger, deps.post, crypto),
        },
        { provide: T.ADMIN, useValue: new AdminService(deps.pool, crypto) },
        { provide: T.IDEMPOTENCY, useValue: new IdempotencyStore(deps.pool) },
        { provide: T.ADMIN_KEYS, useValue: parseAdminKeys(deps.config.ADMIN_KEYS) },
        MerchantGuard,
        CustomerGuard,
        AdminGuard,
        Background,
      ],
    };
  }
}

export async function createApp(deps: AppDeps): Promise<INestApplication> {
  await new Ledger(deps.pool).init();
  const app = await NestFactory.create(PaymentsModule.register(deps), {
    logger: ['error', 'warn'],
  });
  app.useGlobalFilters(new ProblemFilter());
  app.enableShutdownHooks();
  return app;
}
