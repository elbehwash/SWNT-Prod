#!/usr/bin/env node
// Usage: swntq-migrate <migrations dir>   (DATABASE_URL from the environment)
import { createPool, migrate } from './index.js';

const dir = process.argv[2] ?? process.env.MIGRATIONS_DIR ?? 'db/migrations';
const pool = createPool(process.env.DATABASE_URL, 1);
try {
  const applied = await migrate(pool, dir, (m) => console.log(m));
  console.log(applied.length ? `${applied.length} migration(s) applied` : 'database is up to date');
} catch (err) {
  console.error((err as Error).message);
  process.exitCode = 1;
} finally {
  await pool.end();
}
