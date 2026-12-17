import { createPool } from '@swntq/db';
import { JsonEgyptPostGateway } from '@swntq/egypt-post';
import { createApp } from './app.js';
import { loadConfig } from './config.js';

const config = loadConfig();
const pool = createPool(config.DATABASE_URL, config.DB_POOL_MAX);
const post = new JsonEgyptPostGateway({
  baseUrl: config.POST_ADAPTER_URL,
  token: config.POST_ADAPTER_TOKEN,
});
await post.refreshCapabilities().catch((e) => {
  console.warn(
    JSON.stringify({
      level: 'warn',
      msg: 'post-adapter not reachable at start-up; assuming only existing Post operations',
      error: String(e),
    }),
  );
});
const app = await createApp({ config, pool, post });
await app.listen(config.PORT, '0.0.0.0');
console.log(JSON.stringify({ level: 'info', msg: 'payments listening', port: config.PORT }));
