// Inspect the temporary collection exported by scripts/check_memory_anki.py.
// Only the four generated HTML documents and their local media are needed.
import { strict as assert } from 'node:assert';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { chromium, firefox, webkit } from 'playwright';

if (!process.argv[2]) throw new Error('Provide the directory created with --capture');
const directory = resolve(process.argv[2]);
const engine = process.argv[3] ?? 'chromium';
const browser = await ({ chromium, firefox, webkit })[engine].launch({ headless: true });
const results = [];
try {
  const unexpected = [];
  const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
  await page.route(/^https?:/, route => {
    unexpected.push(route.request().resourceType());
    return route.abort();
  });
  for (const face of ['question', 'answer', 'reverse', 'reverse-answer']) {
    const answer = face.endsWith('answer');
    const picture = face !== 'question';
    await page.goto(pathToFileURL(resolve(directory, face + '.html')).href);
    const card = page.locator('.mc-card');
    const text = (await card.innerText()).toLowerCase();
    const accessible = (await card.ariaSnapshot()).toLowerCase();
    for (const content of [text, accessible]) {
      assert.equal(content.includes('goose'), face !== 'reverse', face + ' English cue');
      assert.equal(content.includes('гусь'), picture, face + ' Russian cue');
      assert.equal(content.includes('столик'), answer, face + ' hint visibility');
    }
    assert.equal(await card.locator('.mc-credit').isVisible(), answer, face + ' attribution');
    assert.equal(await card.locator('img').count(), Number(picture));
    if (picture) assert(await card.locator('img').evaluate(img => img.complete && img.naturalWidth > 0));
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await page.screenshot({ path: resolve(directory, engine + '-' + face + '.png'), fullPage: true });
    if (!answer) {
      await card.locator('a.hint').click();
      assert((await card.innerText()).includes('столик'));
    }
    results.push(face);
  }
  assert.deepEqual(unexpected, []);
  console.log(JSON.stringify({ engine, version: browser.version(), results, unexpected }));
} finally {
  await browser.close();
}
