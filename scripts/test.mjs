import { app, run } from './common.mjs';

await run('pnpm', ['run', 'build:app']);
await run(app + '/Contents/MacOS/MacVoco', ['--self-test']);
