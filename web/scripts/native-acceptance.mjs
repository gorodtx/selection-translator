import { strict as assert } from 'node:assert';
import { mkdir, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';

const name = process.argv[2];
if (!['firefox', 'safari'].includes(name)) throw new Error('Expected firefox or safari');
const driver = 'http://127.0.0.1:18767';
const base = 'http://127.0.0.1:18766/';
const target = resolve('test-results/memory/native-' + name);
await mkdir(target, { recursive: true });
const live = process.argv.includes('--live');
const result = { browser: name, live, checks: [] };
let session = '';
async function command(path, body, method = body === undefined ? 'GET' : 'POST') {
  const response = await fetch(driver + session + path, {
    method, headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body), signal: AbortSignal.timeout(20_000),
  });
  const { value } = await response.json();
  if (!response.ok) throw new Error(value.error + ': ' + value.message);
  return value;
}
async function execute(script) {
  return command('/execute/sync', { script, args: [] });
}
async function waitFor(selector) {
  for (let attempt = 0; attempt < 150; attempt++) {
    const element = await execute(`return Boolean(document.querySelector(${JSON.stringify(selector)}))`);
    if (element) return;
    await new Promise(resolve => setTimeout(resolve, 150));
  }
  const reason = await execute('return document.querySelector(".popup-error, .row-status")?.textContent || document.querySelector(".popup-body")?.textContent');
  throw new Error('Missing element ' + selector + ' ' + reason);
}
async function click(label) {
  const found = await command('/element', { using: 'xpath', value: `//button[normalize-space(.)="${label}" or @aria-label="${label}"]` });
  const id = found['element-6066-11e4-a52e-4f735466cecf'];
  await command('/element/' + id + '/click', {});
}
try {
  const alwaysMatch = { browserName: name };
  if (name === 'firefox') alwaysMatch['moz:firefoxOptions'] = {
    binary: '/Applications/Firefox.app/Contents/MacOS/firefox', args: ['-headless', '-no-remote'],
  };
  const created = await command('/session', { capabilities: { alwaysMatch } });
  session = '/session/' + created.sessionId;
  result.version = created.capabilities.browserVersion;
  await command('/timeouts', { implicit: 5000 });
  for (const path of ['', 'site/']) {
    const page = path ? 'site' : 'web';
    await command('/url', { url: base + path });
    await waitFor('.practice-link');
    await click('Попробовать с pillow');
    await waitFor('dialog[open]');
    for (const kind of ['object', 'place']) {
      const row = '.image-row[data-kind=' + kind + ']';
      await waitFor(row + ' .tile[data-origin=example][aria-pressed=true]');
      if (live) {
        const remote = row + ' .tile[data-origin=search]';
        await waitFor(remote + ' img');
        const element = await command('/element', { using: 'css selector', value: remote + ':has(img)' });
        await command('/element/' + element['element-6066-11e4-a52e-4f735466cecf'] + '/click', {});
        await waitFor(remote + '[aria-pressed=true]');
      }
    }
    const selected = await execute(`return Array.from(document.querySelectorAll('.tile[aria-pressed=true]'), node => node.title)`);
    assert.equal(selected.length, 2);
    const query = await execute('return document.querySelector(".image-row input").value');
    assert.equal(query, 'pillow');
    const snap = await command('/screenshot');
    await writeFile(resolve(target, page + '-scene.png'), Buffer.from(snap, 'base64'));
    await click('Запомнить');
    await click('Перевернуть');
    await waitFor('.practice canvas');
    await click('Ещё попытка');
    await click('Закрыть ассоциацию');
    result.checks.push({ page, query, selected });
  }
} catch (error) {
  result.error = error.message;
  if (session) {
    const snapshot = await command('/screenshot');
    await writeFile(resolve(target, 'failed.png'), Buffer.from(snapshot, 'base64'));
  }
  throw error;
} finally {
  if (session) await command('', undefined, 'DELETE');
  await writeFile(resolve(target, 'report.json'), JSON.stringify(result, null, 2));
}
console.log(JSON.stringify(result));
