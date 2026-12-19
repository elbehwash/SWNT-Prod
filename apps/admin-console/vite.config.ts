import { defineConfig, type Plugin } from 'vite'
import react from '@vitejs/plugin-react'

// The demo is opened inside a sandboxed frame where module scripts may be refused, so it is built as
// one classic script instead.
const classicScript = (): Plugin => ({
  name: 'classic-script',
  transformIndexHtml: html => html.replace(/<script type="module" crossorigin/g, '<script defer').replace(/ crossorigin/g, ''),
})

// `npm run dev` proxies the API to a local backend on :8080. `--mode demo` builds the console with an
// in-browser test backend (src/demo.ts) and relative paths, for the browser demo page.
export default defineConfig(({ mode }) => {
  const demo = mode === 'demo'
  return {
    plugins: demo ? [react(), classicScript()] : [react()],
    resolve: { alias: demo ? [] : [{ find: /^\.\/demo$/, replacement: './demo-stub' }] },
    base: demo ? './' : '/',
    define: { __DEMO__: JSON.stringify(demo) },
    build: {
      outDir: demo ? 'dist-demo' : 'dist', sourcemap: false, assetsInlineLimit: 0, modulePreload: !demo,
      rollupOptions: demo ? { output: { format: 'iife', inlineDynamicImports: true } } : {},
    },
    server: { proxy: { '/v1': 'http://localhost:8080' } },
  }
})
