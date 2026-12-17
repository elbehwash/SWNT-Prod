/**
 * post-adapter: the only component with a network route to Egypt Post. Takes
 * JSON commands from inside the cluster, sends Post's XML over mTLS, and logs
 * every call with account numbers and national IDs masked.
 */
import 'reflect-metadata';
import {
  Body,
  Catch,
  Controller,
  Get,
  HttpCode,
  Inject,
  Module,
  Param,
  Post,
  Req,
  type ArgumentsHost,
  type DynamicModule,
  type ExceptionFilter,
  type INestApplication,
} from '@nestjs/common';
import { NestFactory } from '@nestjs/core';
import type { Request } from 'express';
import { timingSafeEqual } from 'node:crypto';
import { z, ZodError } from 'zod';
import {
  ADAPTER_ERROR_HTTP_STATUS,
  PostError,
  PostOperationUnavailableError,
  type EgyptPostGateway,
  type PostOperation,
} from '@swntq/egypt-post';

const GATEWAY = Symbol('GATEWAY');
const TOKEN = Symbol('TOKEN');

const id = z.string().min(1).max(64);
const digits = z.string().regex(/^\d{1,30}$/);
const piastres = z.number().int().min(0).max(1_000_000_000_000);

const schemas: Record<PostOperation, z.ZodTypeAny> = {
  register: z
    .object({
      msgId: id,
      identityNum: z.string().regex(/^\d{14}$/),
      mobileNum: z.string().regex(/^0\d{10}$/),
      customerName: z.string().min(1).max(120),
      customerType: z.enum(['I', 'C']),
    })
    .strict(),
  execute: z
    .object({
      msgId: id,
      trxId: id,
      regId: digits,
      acctNum: digits,
      trnsCode: z.string().max(4),
      operationCode: z.string().max(4),
      amount: piastres.refine((v) => v > 0),
      beneficiaryFees: piastres,
      companyFees: piastres,
    })
    .strict(),
  reverse: z.object({ msgId: id, regId: digits, orgTransId: id }).strict(),
  statusInquiry: z.object({ msgId: id, trxId: id }).strict(),
  balanceInquiry: z.object({ msgId: id, regId: digits, acctNum: digits }).strict(),
  credit: z
    .object({
      msgId: id,
      trxId: id,
      acctNum: digits,
      amount: piastres.refine((v) => v > 0),
      narrative: z.string().max(140),
    })
    .strict(),
  statement: z.object({ date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/) }).strict(),
};

@Catch()
class AdapterErrorFilter implements ExceptionFilter {
  catch(err: unknown, host: ArgumentsHost) {
    const res = host.switchToHttp().getResponse();
    if (err instanceof PostError) {
      res.status(ADAPTER_ERROR_HTTP_STATUS[err.code]).json({
        code: err.code,
        message: err.message,
        ...(err instanceof PostOperationUnavailableError ? { operation: err.operation } : {}),
      });
    } else if (err instanceof ZodError) {
      res.status(400).json({
        code: 'validation_failed',
        message: err.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '),
      });
    } else if ((err as { status?: number })?.status === 401) {
      res.status(401).json({ code: 'unauthorized' });
    } else if ((err as { status?: number })?.status === 404) {
      res.status(404).json({ code: 'not_found' });
    } else {
      console.error(JSON.stringify({ level: 'error', msg: 'adapter error', error: String(err) }));
      res.status(500).json({ code: 'internal_error' });
    }
  }
}

@Controller()
class AdapterController {
  constructor(
    @Inject(GATEWAY) private readonly post: EgyptPostGateway,
    @Inject(TOKEN) private readonly token: string | undefined,
  ) {}

  private auth(req: Request) {
    if (!this.token) return;
    const got = Buffer.from((req.header('authorization') ?? '').replace(/^Bearer\s+/i, ''));
    const want = Buffer.from(this.token);
    if (got.length !== want.length || !timingSafeEqual(got, want))
      throw Object.assign(new Error('unauthorized'), { status: 401 });
  }

  @Get('healthz')
  health() {
    return { ok: true };
  }

  @Get('internal/v1/post/capabilities')
  capabilities(@Req() req: Request) {
    this.auth(req);
    return this.post.capabilities();
  }

  @Post('internal/v1/post/:op')
  @HttpCode(200)
  async call(@Req() req: Request, @Param('op') op: string, @Body() body: unknown) {
    this.auth(req);
    if (!(op in schemas)) throw Object.assign(new Error('not found'), { status: 404 });
    const operation = op as PostOperation;
    const input = schemas[operation].parse(body);
    const fn = this.post[operation] as (r: unknown) => Promise<unknown>;
    return fn.call(this.post, input);
  }
}

@Module({})
class AdapterModule {
  static register(post: EgyptPostGateway, token?: string): DynamicModule {
    return {
      module: AdapterModule,
      controllers: [AdapterController],
      providers: [
        { provide: GATEWAY, useValue: post },
        { provide: TOKEN, useValue: token },
      ],
    };
  }
}

export async function createAdapterApp(
  post: EgyptPostGateway,
  token?: string,
): Promise<INestApplication> {
  const app = await NestFactory.create(AdapterModule.register(post, token), {
    logger: ['error', 'warn'],
  });
  app.useGlobalFilters(new AdapterErrorFilter());
  app.enableShutdownHooks();
  return app;
}

/** Mask everything but the last 4 characters of long numbers in log lines. */
export function mask(value: string | undefined): string | undefined {
  if (!value) return value;
  return value.length <= 4
    ? '****'
    : `${'*'.repeat(Math.min(value.length - 4, 12))}${value.slice(-4)}`;
}
