import { PostSimulator } from './simulator.js';

const port = Number(process.env.PORT ?? 8090);
const sim = new PostSimulator({ hangMs: Number(process.env.SIM_HANG_MS ?? 15_000) });
const url = await sim.listen(port, '0.0.0.0');
console.log(JSON.stringify({ msg: 'Egypt Post simulator listening', url, synthetic: true }));
for (const sig of ['SIGINT', 'SIGTERM'] as const) {
  process.on(sig, () => void sim.close().then(() => process.exit(0)));
}
