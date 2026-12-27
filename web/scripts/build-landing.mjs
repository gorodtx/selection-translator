import { cp, mkdir, readFile, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';

const source = resolve('../site');
const target = resolve('dist/site');
const manifest = JSON.parse(await readFile('dist/.vite/manifest.json', 'utf8'));
const entry = manifest['index.html'];
if (!entry?.isEntry || !entry.css?.length) throw new Error('Missing demo entry or styles');
const shell = await readFile(resolve(source, 'index.html'), 'utf8');
const marker = '<!-- translator-demo -->';
if (shell.split(marker).length !== 2) throw new Error('Missing or duplicated landing entry');
const assets = [
  ...entry.css.map(path => `<link rel="stylesheet" href="../${path}">`),
  `<script type="module" src="../${entry.file}"></script>`,
].join('\n  ');
await mkdir(target, { recursive: true });
for (const name of ['app.js', 'media.js', 'style.css', 'assets']) {
  await cp(resolve(source, name), resolve(target, name), { recursive: true });
}
await writeFile(resolve(target, 'index.html'), shell.replace(marker, assets));
