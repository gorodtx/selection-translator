import { firefox, chromium, webkit } from '@playwright/test';
import { mkdir, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';

const base = process.argv[2] ?? 'http://127.0.0.1:8768/';
const live = process.argv.includes('--live');
const evidence = resolve(process.env.TRANSLATOR_BROWSER_EVIDENCE ?? `../docs/demo/evidence/${live ? 'live' : 'local'}-${process.argv.find(arg => arg.startsWith('--browser='))?.split('=')[1] ?? 'firefox'}`);
await mkdir(evidence, { recursive: true });
const engine = process.argv.find(arg => arg.startsWith('--browser='))?.split('=')[1] ?? 'firefox';
if (!['firefox', 'chromium', 'webkit'].includes(engine)) throw new Error('Unknown browser engine');
const browser = await ({ firefox, chromium, webkit })[engine].launch({ headless: true });
const facts = { base, live, browser: engine, version: browser.version(), results: [], errors: [] };
function check(condition, name, detail = '') { facts.results.push({ name, pass: Boolean(condition), detail }); if (!condition) throw new Error(`${name}: ${detail}`); }
async function point(page, index) {
  return page.locator('.curved-text text').evaluate((node, index) => {
    const rect = node.getExtentOfChar(index);
    const point = new DOMPoint(rect.x + rect.width / 2, rect.y + rect.height / 2).matrixTransform(node.getScreenCTM());
    return { x: point.x, y: point.y };
  }, index);
}
try {
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 }, colorScheme: 'light', reducedMotion: 'reduce' });
  const page = await context.newPage();
  page.on('pageerror', error => facts.errors.push(error.message));
  page.on('console', message => { if (message.type() === 'error') facts.errors.push(message.text()); });
  await page.goto(base); await page.evaluate(() => document.fonts.ready); await page.waitForTimeout(150);
  const initial = await page.locator('.curved-text text').textContent();
  if (!live) {
    const requests = [];
    await page.route('**/api/translate', async route => {
      requests.push(route.request().postDataJSON().text);
      await route.fulfill({ json: {} });
    });
    const translate = page.getByRole('button', { name: 'Перевести' });
    await translate.focus();
    await page.keyboard.press('Enter');
    await page.getByRole('alert').waitFor();
    check(requests.length === 1 && requests[0] === initial, 'keyboard submits whole sample once');
    await page.getByRole('button', { name: /Повторить перевод/ }).click();
    await page.getByRole('alert').waitFor();
    check(requests.length === 2 && requests[1] === initial, 'retry preserves the query');
    await page.keyboard.press('Escape');
    await page.waitForSelector('.demo-controls button:focus', { timeout: 3000 });
    check(await translate.evaluate(node => document.activeElement === node), 'Escape returns focus to translate');
    const history = page.getByRole('button', { name: 'История переводов' });
    await history.click();
    await page.getByRole('button', { name: 'Закрыть историю' }).waitFor();
    await page.keyboard.press('Escape');
    check(await history.evaluate(node => document.activeElement === node), 'history restores keyboard focus');
    const edit = page.getByRole('button', { name: 'Свой текст' });
    const input = page.getByLabel('Ваша фраза на английском');
    await edit.click();
    await input.fill('   ');
    check(await translate.isDisabled(), 'blank input cannot be sent');
    await input.fill('take off');
    await page.getByRole('button', { name: 'Готово' }).click();
    check(requests.length === 2, 'editing does not submit text');
    await translate.click();
    await page.getByRole('alert').waitFor();
    check(requests.length === 3 && requests[2] === 'take off', 'custom text replaces the sample');
    await page.getByRole('button', { name: 'Закрыть перевод' }).click();
    await page.unroute('**/api/translate');
    await page.reload();
    await page.evaluate(() => document.fonts.ready);
  }
  // The legacy landing has an introduction above the demo. Bring the actual
  // arc into view before calculating screen coordinates in either layout.
  await page.locator('.curved-text').evaluate(node => node.scrollIntoView({ block: 'center' }));
  for (let index = 3; index <= 20; index++) {
    const p = await point(page, index); await page.mouse.move(p.x, p.y);
    if (index === 3) await page.mouse.down();
  }
  await page.mouse.up();
  const selection = await page.evaluate(() => getSelection()?.toString().trim());
  check(selection && initial.includes(selection), 'native desktop drag selection', selection);
  check(await page.getByRole('button', { name: 'Перевести', exact: false }).isEnabled(), 'translation button enabled');
  await page.screenshot({ path: `${evidence}/desktop-light.png`, fullPage: true });
  if (live) {
    const phraseResponse = page.waitForResponse(response => response.url().endsWith('/api/translate') && response.request().method() === 'POST');
    await page.getByRole('button', { name: 'Перевести', exact: false }).click();
    const response = await phraseResponse;
    const answer = await response.json();
    check(response.ok() && answer.status === 'success' && /[а-яё]/i.test(answer.translation), 'real selected-fragment translation', JSON.stringify({ status: response.status(), source: answer.source, translation: answer.translation }));
    await page.locator('.translation').waitFor({ timeout: 20_000 });
    await page.screenshot({ path: `${evidence}/desktop-result.png`, fullPage: true });
    await page.getByRole('button', { name: 'Закрыть перевод' }).click();
  }
  await page.getByRole('button', { name: 'Свой текст' }).click();
  await page.getByLabel('Ваша фраза на английском').fill('bank');
  await page.getByRole('button', { name: 'Готово' }).click();
  if (live) {
    await page.locator('.curved-text').evaluate(node => node.scrollIntoView({ block: 'center' }));
    const word = await point(page, 1);
    await page.mouse.dblclick(word.x, word.y);
    check(await page.evaluate(() => getSelection()?.toString().trim() === 'bank'), 'double click selects the edited word');
    const pending = page.waitForResponse(response => response.url().endsWith('/api/translate') && response.request().method() === 'POST');
    await page.getByRole('button', { name: 'Перевести', exact: false }).click();
    const response = await pending, result = await response.json();
    check(response.ok() && result.original === 'bank' && result.status === 'success' && /[а-яё]/i.test(result.translation), 'real desktop word translation after editing', JSON.stringify({ original: result.original, translation: result.translation }));
    await page.locator('.translation').waitFor();
  }
  await page.emulateMedia({ colorScheme: 'dark' });
  await page.waitForTimeout(150);
  await page.screenshot({ path: `${evidence}/desktop-dark.png`, fullPage: true });
  if (live) {
    await page.getByRole('button', { name: 'Закрыть перевод' }).click();
    await page.getByRole('button', { name: 'История переводов' }).click();
    check(await page.getByRole('button', { name: /bank.*банк/i }).isVisible(), 'history contains actual translated word');
    await page.getByRole('button', { name: 'Закрыть историю' }).click();
  }
  await page.getByRole('button', { name: 'Как попробовать перевод?' }).focus();
  check(await page.getByRole('button', { name: 'Как попробовать перевод?' }).evaluate(node => node === document.activeElement), 'FAQ control accepts keyboard focus');
  await page.keyboard.press('Enter');
  check(await page.getByText('Для перевода отдельного слова', { exact: false }).isVisible(), 'keyboard Enter opens FAQ');
  await page.keyboard.press('Enter');
  await page.getByRole('button', { name: 'Как попробовать перевод?' }).click();
  check(await page.getByText('Для перевода отдельного слова', { exact: false }).isVisible(), 'FAQ opens');
  await context.close();

  const mobile = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: true, userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile', colorScheme: 'light', reducedMotion: 'reduce' });
  const phone = await mobile.newPage(); phone.on('pageerror', error => facts.errors.push(error.message));
  phone.on('console', message => { if (message.type() === 'error') facts.errors.push(message.text()); });
  await phone.goto(base); await phone.evaluate(() => document.fonts.ready);
  const p = await point(phone, 18); await phone.touchscreen.tap(p.x, p.y);
  await phone.waitForTimeout(100);
  check((await phone.locator('.selection-hint').textContent()).startsWith('Выбрано:'), 'mobile tap selection');
  check(await phone.evaluate(() => document.documentElement.scrollWidth <= innerWidth), '390px no horizontal overflow');
  if (live) {
    const sampleResponse = phone.waitForResponse(response => response.url().endsWith('/api/translate') && response.request().method() === 'POST');
    await phone.getByRole('button', { name: 'Перевести', exact: false }).click();
    const sample = await sampleResponse;
    const translated = await sample.json();
    check(sample.ok() && translated.original === initial && translated.status === 'success'
      && /книг/i.test(translated.translation) && /поезд|электричк/i.test(translated.translation)
      && /утр/i.test(translated.translation), 'full sample retains the book, train and morning', translated.translation);
    await phone.locator('.translation').waitFor();
    await phone.getByRole('button', { name: 'Закрыть перевод' }).click();
    await phone.getByRole('button', { name: 'Свой текст' }).click(); await phone.getByLabel('Ваша фраза на английском').fill('bank'); await phone.getByRole('button', { name: 'Готово' }).click();
    const word = await point(phone, 1); await phone.touchscreen.tap(word.x, word.y);
    const responsePromise = phone.waitForResponse(response => response.url().endsWith('/api/translate') && response.request().method() === 'POST');
    await phone.getByRole('button', { name: 'Перевести', exact: false }).click();
    const response = await responsePromise;
    const result = await response.json();
    check(response.ok() && result.status === 'success' && /[а-яё]/i.test(result.translation), 'real successful en-ru API response', JSON.stringify({ status: result.status, translation: result.translation }));
    await phone.locator('.translation').waitFor({ timeout: 20_000 });
    check((await phone.locator('.translation').textContent()).length > 0, 'real mobile word translation');
  }
  await phone.screenshot({ path: `${evidence}/mobile-light.png`, fullPage: true });
  if (live) await phone.getByRole('button', { name: 'Закрыть перевод' }).click();
  await phone.getByRole('button', { name: 'Свой текст' }).click();
  await phone.getByLabel('Ваша фраза на английском').fill('The quick brown fox jumps over the lazy dog. '.repeat(5).slice(0, 200));
  await phone.getByRole('button', { name: 'Готово' }).click();
  check(await phone.evaluate(() => document.documentElement.scrollWidth <= innerWidth), '200-character mobile text has no horizontal overflow');
  check(await phone.locator('.curved-text text').evaluate(node => Number.parseFloat(getComputedStyle(node).fontSize) < 24), 'long text reduces font size');
  await phone.emulateMedia({ colorScheme: 'dark' });
  await phone.waitForTimeout(150);
  await phone.screenshot({ path: `${evidence}/mobile-dark.png`, fullPage: true });
  await mobile.close();
  check(facts.errors.length === 0, 'no page errors', facts.errors.join('; '));
} finally {
  await browser.close(); await writeFile(`${evidence}/browser-${live ? 'live' : 'local'}-${engine}.json`, JSON.stringify(facts, null, 2));
}
console.log(JSON.stringify(facts));
