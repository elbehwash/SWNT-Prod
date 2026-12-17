import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vitest/config';

const src = (pkg: string) =>
  fileURLToPath(new URL(`./packages/${pkg}/src/index.ts`, import.meta.url));

const alias = {
  '@swntq/money': src('money'),
  '@swntq/db': src('db'),
  '@swntq/fees': src('fees'),
  '@swntq/ledger': src('ledger'),
  '@swntq/egypt-post': src('egypt-post'),
  '@swntq/post-simulator': fileURLToPath(
    new URL('./services/post-simulator/src/simulator.ts', import.meta.url),
  ),
};

export default defineConfig({
  resolve: { alias },
  test: {
    projects: [
      {
        resolve: { alias },
        test: {
          name: 'unit',
          include: ['packages/**/src/**/*.test.ts', 'services/**/src/**/*.test.ts'],
          exclude: ['**/*.db.test.ts', '**/node_modules/**'],
        },
      },
      {
        resolve: { alias },
        test: {
          name: 'db',
          // Integration tests against a real PostgreSQL (DATABASE_URL). They share one
          // database, so files run one at a time.
          include: ['packages/**/src/**/*.db.test.ts', 'services/**/src/**/*.db.test.ts'],
          fileParallelism: false,
          testTimeout: 30_000,
          hookTimeout: 30_000,
        },
      },
    ],
  },
});
