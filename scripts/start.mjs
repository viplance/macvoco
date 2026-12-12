import { app, capture, run } from './common.mjs';

// Exact process name, never a broad substring match.
try {
  capture('pkill', ['-x', 'MacVoco']);
} catch (error) {
  if (error.status !== 1) throw error;
}

for (let i = 0; i < 30; i++) {
  let running = false;
  try {
    running = Boolean(capture('pgrep', ['-x', 'MacVoco']));
  } catch (error) {
    if (error.status !== 1) throw error;
  }
  if (!running) break;
  if (i === 29) throw new Error('Previous MacVoco instance did not terminate.');
  await new Promise(resolve => setTimeout(resolve, 100));
}

await run('pnpm', ['run', 'build:app']);
await run('open', [app]);
await new Promise(resolve => setTimeout(resolve, 1500));

const pids = capture('pgrep', ['-x', 'MacVoco']).split('\n').filter(Boolean);
if (pids.length !== 1) throw new Error(`Expected one MacVoco process, got ${pids.length}`);
console.log(`MacVoco running, PID ${pids[0]}`);
