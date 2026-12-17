/**
 * Client for the internal post-adapter service (JSON over HTTP inside the
 * cluster). The payments service uses this; only the adapter speaks XML to Post.
 * Errors travel as { code, message } and are turned back into the same classes.
 */
import {
  PostError,
  PostOperationUnavailableError,
  PostOutcomeUnknownError,
  PostUnavailableError,
  type EgyptPostGateway,
  type GatewayCapabilities,
  type PostOperation,
} from './types.js';

export const ADAPTER_ERROR_HTTP_STATUS: Record<PostError['code'], number> = {
  post_operation_unavailable: 501,
  post_unavailable: 503,
  post_outcome_unknown: 504,
  post_protocol_error: 502,
};

export interface JsonGatewayOptions {
  baseUrl: string; // e.g. http://post-adapter:8080
  timeoutMs?: number;
  token?: string; // shared service token (mTLS via the mesh in production)
}

export class JsonEgyptPostGateway implements EgyptPostGateway {
  private caps: GatewayCapabilities | null = null;

  constructor(private readonly opts: JsonGatewayOptions) {}

  private async call<T>(op: PostOperation | 'capabilities', body?: unknown): Promise<T> {
    let res: Response;
    try {
      res = await fetch(new URL(`/internal/v1/post/${op}`, this.opts.baseUrl), {
        method: body === undefined ? 'GET' : 'POST',
        headers: {
          'content-type': 'application/json',
          ...(this.opts.token ? { authorization: `Bearer ${this.opts.token}` } : {}),
        },
        body: body === undefined ? undefined : JSON.stringify(body),
        // a little longer than the adapter's own timeout towards Post
        signal: AbortSignal.timeout(this.opts.timeoutMs ?? 12_000),
      });
    } catch (e) {
      const err = e as Error & { cause?: { code?: string } };
      if (err.cause?.code === 'ECONNREFUSED')
        throw new PostUnavailableError('post-adapter unreachable');
      throw new PostOutcomeUnknownError(`post-adapter call failed: ${err.message}`);
    }
    const json = (await res.json().catch(() => null)) as {
      code?: string;
      message?: string;
      operation?: PostOperation;
    } | null;
    if (res.ok) return json as T;
    switch (json?.code) {
      case 'post_operation_unavailable':
        throw new PostOperationUnavailableError((json.operation ?? op) as PostOperation);
      case 'post_unavailable':
        throw new PostUnavailableError(json.message ?? 'Egypt Post unavailable');
      case 'post_outcome_unknown':
        throw new PostOutcomeUnknownError(json.message ?? 'Egypt Post outcome unknown');
      default:
        throw new PostOutcomeUnknownError(`post-adapter replied HTTP ${res.status}`);
    }
  }

  async refreshCapabilities(): Promise<GatewayCapabilities> {
    this.caps = await this.call<GatewayCapabilities>('capabilities');
    return this.caps;
  }

  capabilities(): GatewayCapabilities {
    return (
      this.caps ?? {
        register: true,
        execute: true,
        reverse: true,
        statusInquiry: false,
        balanceInquiry: false,
        credit: false,
        statement: false,
      }
    );
  }

  register = (req: Parameters<EgyptPostGateway['register']>[0]) =>
    this.call<Awaited<ReturnType<EgyptPostGateway['register']>>>('register', req);
  execute = (req: Parameters<EgyptPostGateway['execute']>[0]) =>
    this.call<Awaited<ReturnType<EgyptPostGateway['execute']>>>('execute', req);
  reverse = (req: Parameters<EgyptPostGateway['reverse']>[0]) =>
    this.call<Awaited<ReturnType<EgyptPostGateway['reverse']>>>('reverse', req);
  statusInquiry = (req: Parameters<EgyptPostGateway['statusInquiry']>[0]) =>
    this.call<Awaited<ReturnType<EgyptPostGateway['statusInquiry']>>>('statusInquiry', req);
  balanceInquiry = (req: Parameters<EgyptPostGateway['balanceInquiry']>[0]) =>
    this.call<Awaited<ReturnType<EgyptPostGateway['balanceInquiry']>>>('balanceInquiry', req);
  credit = (req: Parameters<EgyptPostGateway['credit']>[0]) =>
    this.call<Awaited<ReturnType<EgyptPostGateway['credit']>>>('credit', req);
  statement = (req: Parameters<EgyptPostGateway['statement']>[0]) =>
    this.call<Awaited<ReturnType<EgyptPostGateway['statement']>>>('statement', req);
}
