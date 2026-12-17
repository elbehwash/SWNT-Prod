import { HttpEgyptPostGateway } from '@swntq/egypt-post';
import { z } from 'zod';
import { createAdapterApp, mask } from './app.js';

const env = z
  .object({
    PORT: z.coerce.number().int().default(8080),
    POST_BASE_URL: z.string().url(),
    POST_TIMEOUT_MS: z.coerce.number().int().positive().default(10_000),
    POST_MAX_CONNECTIONS: z.coerce.number().int().positive().default(50),
    /** true only against the simulator: enables status, balance, credit and statement. */
    POST_EXTENSIONS_ENABLED: z.enum(['true', 'false']).default('false'),
    POST_TLS_CERT_FILE: z.string().optional(),
    POST_TLS_KEY_FILE: z.string().optional(),
    POST_TLS_CA_FILE: z.string().optional(),
    ADAPTER_TOKEN: z.string().min(16).optional(),
    NODE_ENV: z.string().default('development'),
  })
  .parse(process.env);

if (env.NODE_ENV === 'production' && env.POST_EXTENSIONS_ENABLED === 'true') {
  throw new Error(
    'POST_EXTENSIONS_ENABLED must be false in production until Egypt Post offers those operations',
  );
}

const gateway = new HttpEgyptPostGateway({
  baseUrl: env.POST_BASE_URL,
  timeoutMs: env.POST_TIMEOUT_MS,
  maxConnections: env.POST_MAX_CONNECTIONS,
  extensionsEnabled: env.POST_EXTENSIONS_ENABLED === 'true',
  tls: {
    certFile: env.POST_TLS_CERT_FILE,
    keyFile: env.POST_TLS_KEY_FILE,
    caFile: env.POST_TLS_CA_FILE,
  },
  onCall: (log) =>
    console.log(
      JSON.stringify({
        level: log.outcome === 'ok' ? 'info' : 'warn',
        msg: 'egypt post call',
        ...log,
        trxId: log.trxId,
        msgId: mask(log.msgId),
      }),
    ),
});

const app = await createAdapterApp(gateway, env.ADAPTER_TOKEN);
await app.listen(env.PORT, '0.0.0.0');
console.log(
  JSON.stringify({
    level: 'info',
    msg: 'post-adapter listening',
    port: env.PORT,
    extensions: env.POST_EXTENSIONS_ENABLED,
  }),
);
