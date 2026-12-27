import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { readFile } from 'node:fs/promises';
import { preview } from 'vite';

// Serve the already built pages on loopback. The acceptance script supplies
// all API responses in this mode, without forwarding to a developer backend.
const block = await readFile(new URL('../../deploy/translator/Caddyfile.block', import.meta.url), 'utf8');
const policy = block.match(/Content-Security-Policy\s+"([^"]+)"/i)?.[1];
if (!policy) throw new Error('Missing production content security policy');
const server = await preview({
  configFile: false,
  preview: { host: '127.0.0.1', port: 0, open: false, headers: { 'Content-Security-Policy': policy } },
});
try {
  const address = server.httpServer.address();
  if (!address || typeof address === 'string') throw new Error('No local preview port');
  const base = 'http://127.0.0.1:' + address.port + '/';
  const child = spawn(process.execPath, ['scripts/memory-acceptance.mjs', base, '--browser=chromium'], { stdio: 'inherit' });
  const [code] = await once(child, 'exit');
  process.exitCode = code ?? 1;
} finally {
  await server.close();
}
