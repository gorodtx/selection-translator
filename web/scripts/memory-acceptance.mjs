import { chromium, firefox, webkit } from '@playwright/test';
import { strict as assert } from 'node:assert';
import { mkdir, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';

const engine = process.argv.find(arg => arg.startsWith('--browser='))?.split('=')[1] ?? 'chromium';
const live = process.argv.includes('--live');
const base = new URL(process.argv[2] ?? 'http://127.0.0.1:18766/');
if (!['127.0.0.1', 'localhost'].includes(base.hostname)) throw new Error('Local preview only');
const directory = resolve('test-results/memory', engine + (live ? '-live' : ''));
await mkdir(directory, { recursive: true });
const browser = await ({ chromium, firefox, webkit, chrome: chromium })[engine].launch({
  headless: true, ...(engine === 'chrome' ? { channel: 'chrome' } : {}),
});
const report = { engine, version: browser.version(), live, checks: [], errors: [] };
let completed = false;
const button = (page, name) => page.getByRole('button', { name, exact: true });
const rows = page => page.locator('.image-row');
const scene = page => page.locator('.preview canvas');
const images = page => page.locator('.tile[aria-pressed=true]');
const testPhoto = (bytes, name = 'sample.png') => ({ name, mimeType: 'image/png', buffer: bytes });
const equalPixels = (page, selector) => page.locator(selector).evaluate(node => {
  const data = node.getContext('2d').getImageData(0, 0, node.width, node.height).data;
  let hash = 0;
  for (const byte of data) hash = Math.imul(hash ^ byte, 16777619);
  return hash;
});

async function sample(page, color, background = 'white') {
  const bytes = await page.evaluate(async ({ color, background }) => {
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = 96;
    const ctx = canvas.getContext('2d');
    ctx.fillStyle = background;
    ctx.fillRect(0, 0, 96, 96);
    ctx.fillStyle = color;
    ctx.fillRect(24, 24, 48, 48);
    const blob = await new Promise(resolve => canvas.toBlob(resolve));
    return Array.from(new Uint8Array(await blob.arrayBuffer()));
  }, { color, background });
  return Buffer.from(bytes);
}

async function fixture(page) {
  const object = await sample(page, 'navy');
  const place = await sample(page, 'white', 'orange');
  const alternate = await sample(page, 'red');
  const old = await sample(page, 'green');
  const requests = [];
  let unavailable = true;
  let stale = false, finish, finishLate;
  const wait = new Promise(resolve => { finish = resolve; });
  const delayed = new Promise(resolve => { finishLate = resolve; });
  // Force a transport that ignores cancellation for the first A. A-B-A
  // catches stale writes that checking the current media ID cannot catch.
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'geolocation', { value: {
      getCurrentPosition: (_, reject) => reject({ code: 1 }),
    } });
    const fetch = window.fetch;
    let first = true;
    window.fetch = async (input, options) => {
      if ((first && String(input).endsWith('/media/object-0')) || String(input).endsWith('/media/late-0')) {
        first = false;
        const response = await fetch(input, { ...options, signal: undefined });
        if (String(input).endsWith('/media/late-0')) window.lateReturned = true;
        else window.firstReturned = true;
        return response;
      }
      return fetch(input, options);
    };
  });
  await page.route('**/api/**', async route => {
    const { pathname, search } = new URL(route.request().url());
    const input = route.request().postDataJSON();
    requests.push({ pathname, input, thumbnail: !!search });
    if (pathname === '/api/translate') {
      // Synthetic contract response, never used in the live test.
      const { text } = input;
      return route.fulfill({ json: {
        original: text, status: 'success', source: 'shared-pipeline', lexical: null,
        translation: 'А ' + text + '; Б ' + text, examples: [], definitions: [],
      } });
    }
    if (pathname === '/api/associations') {
      const term = input.meaning.startsWith('А ') ? 'sense-a' : 'sense-b';
      return route.fulfill({ json: { synonyms: [term], related: [], sounds: ['sound'], actions: ['action'] } });
    }
    if (pathname === '/api/images') {
      const { query, kind, page: number } = input;
      if (query === 'retry' && unavailable) {
        unavailable = false;
        return route.fulfill({ status: 502, json: { detail: 'unavailable' } });
      }
      if (query === 'offline') return route.abort('internetdisconnected');
      if (query === 'timeout') return route.fulfill({ status: 504, json: { detail: 'timeout' } });
      if (query === 'limited') return route.fulfill({ status: 429, headers: { 'Retry-After': '60' }, json: { detail: 'limit' } });
      if (query === 'empty') return route.fulfill({ json: { items: [], more: false } });
      const items = Array.from({ length: 10 }, (_, index) => {
        const id = (['late', 'quota'].includes(query) ? query : kind) + '-' + ((number - 1) * 10 + index);
        return { id, title: id, source: 'https://example.org/' + id, author: 'Test', license: 'CC0' };
      });
      return route.fulfill({ json: { items, more: number === 1 } });
    }
    const id = pathname.split('/').at(-1);
    if (id.startsWith('quota-')) return route.fulfill({ status: 429, headers: { 'Retry-After': '60' } });
    let data = id.startsWith('place') ? place : id === 'object-1' ? alternate : object;
    if (id === 'object-0' && !search && !stale) {
      stale = true;
      await wait;
      data = old;
    }
    if (id === 'late-0' && !search) {
      await delayed;
      data = old;
    }
    return route.fulfill({ contentType: 'image/png', body: data });
  });
  return { object, alternate, place, requests, finish, finishLate, started: () => stale };
}

async function translate(page, text) {
  await button(page, 'Свой текст').click();
  await page.locator('#english-text').fill(text);
  await button(page, 'Перевести').click();
  await button(page, 'Создать ассоциацию').waitFor({ timeout: 20_000 });
}

async function open(page) {
  await button(page, 'Создать ассоциацию').click();
  await page.getByRole('dialog').waitFor();
  await scene(page).waitFor();
  assert.equal(await rows(page).count(), 2);
}

async function select(page, name) {
  const tile = button(page, name);
  await tile.click();
  await page.locator('.tile[aria-pressed=true][title="' + name + '"]').waitFor();
}

async function gesture(page, dx, dy) {
  const canvas = scene(page);
  await canvas.scrollIntoViewIfNeeded();
  const { x, y, width, height } = await canvas.boundingBox();
  await page.mouse.move(x + width / 2, y + height / 2);
  await page.mouse.down();
  await page.mouse.move(x + width / 2 + dx, y + height / 2 + dy, { steps: 6 });
  await page.mouse.up();
}

async function localTransfer(target, type, bytes) {
  await target.evaluate((node, { type, bytes }) => {
    const data = new DataTransfer();
    data.items.add(new File([new Uint8Array(bytes)], 'private.png', { type: 'image/png' }));
    const options = { bubbles: true, cancelable: true };
    const event = type === 'drop'
      ? new DragEvent('drop', { ...options, dataTransfer: data })
      : new ClipboardEvent('paste', { ...options, clipboardData: data });
    if (type === 'paste' && !event.clipboardData?.files.length) {
      // Some engines strip files from synthetic ClipboardEvents.
      Object.defineProperty(event, 'clipboardData', { value: data });
    }
    node.dispatchEvent(event);
  }, { type, bytes: [...bytes] });
}

async function swipe(page, rail) {
  const client = await page.context().newCDPSession(page);
  const bounds = await rail.boundingBox();
  const y = Math.round(bounds.y + bounds.height / 2);
  const x = Math.round(bounds.x + bounds.width * 0.8);
  for (let index = 0; index <= 8; index++) {
    await client.send('Input.dispatchTouchEvent', {
      type: index ? 'touchMove' : 'touchStart', touchPoints: [{ x: x - index * 16, y }],
    });
  }
  await client.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
  await client.detach();
}

async function checkScene(page, data, name, mobile) {
  const canvas = '.preview canvas';
  await translate(page, 'bank');
  assert.deepEqual(data.requests.map(request => request.pathname), ['/api/translate']);
  await open(page);
  for (const height of [740, 850]) {
    await page.setViewportSize({ width: mobile ? 390 : 1440, height });
    const action = await button(page, 'Запомнить').boundingBox();
    assert(action && action.y > 0 && action.y + action.height <= height, 'Save action stays in view');
  }
  await page.setViewportSize({ width: mobile ? 390 : 1440, height: mobile ? 844 : 960 });
  if (mobile) await button(page, 'Монтаж').click();
  await button(page, 'object-0').waitFor();
  await button(page, 'place-0').waitFor();
  await page.locator('.tile[aria-pressed=true][title="place-0"]').waitFor();
  // The selected tile uses the scene canvas. An unselected search result in
  // each row must also decode under the production image policy.
  await page.waitForFunction(() => ['object', 'place'].every(kind =>
    [...document.querySelectorAll('.image-row[data-kind=' + kind + '] .tile[data-origin=search] img')]
      .some(image => image.complete && image.naturalWidth > 0)));
  assert(data.started());
  assert.equal(await page.getByLabel('Запрос «Образ»').inputValue(), 'sense-a');
  assert.equal(await page.getByLabel('Запрос «Место»').inputValue(), 'cafe interior');
  await select(page, 'object-1');
  const middle = await equalPixels(page, canvas);
  await select(page, 'object-0');
  assert.notEqual(await equalPixels(page, canvas), middle);
  await button(page, 'Убрать фон').click();
  const cut = await equalPixels(page, canvas);
  await button(page, 'Стереть').click();
  await gesture(page, 24, 0);
  const erased = await equalPixels(page, canvas);
  assert.notEqual(cut, erased);
  data.finish();
  await page.waitForFunction(() => window.firstReturned);
  await page.waitForTimeout(100);
  assert.equal(await equalPixels(page, canvas), erased);
  await button(page, 'Отменить').click();
  assert.equal(await equalPixels(page, canvas), cut);
  await button(page, 'Повторить').click();
  assert.equal(await equalPixels(page, canvas), erased);
  await button(page, 'Кисть').click();
  await gesture(page, 24, 0);
  assert.notEqual(await equalPixels(page, canvas), erased);
  await button(page, 'Сдвиг').click();
  const before = await equalPixels(page, canvas);
  await gesture(page, 27, -16);
  assert.notEqual(await equalPixels(page, canvas), before);
  await scene(page).press('ArrowRight');
  await page.getByLabel('Поворот', { exact: true }).press('ArrowRight');
  await page.getByLabel('Масштаб', { exact: true }).press('ArrowRight');
  await button(page, 'Отразить').click();
  await select(page, 'object-1');
  assert.equal(data.requests.filter(r => r.pathname.endsWith('/media/object-1') && !r.thumbnail).length, 1);
  assert.equal(await page.getByLabel('Поворот', { exact: true }).inputValue(), '1');
  assert.equal(await page.getByLabel('Масштаб', { exact: true }).inputValue(), '1.01');
  const strips = page.locator('.strip');
  if (mobile && ['chrome', 'chromium'].includes(engine)) {
    await strips.first().evaluate(node => node.scrollIntoView({ block: 'center' }));
    await swipe(page, strips.first());
    await page.waitForFunction(() => document.querySelector('.strip').scrollLeft > 0);
  } else {
    await button(page, 'Вперёд · Образ').click();
  }
  assert((await strips.first().evaluate(node => node.scrollLeft)) > 0);
  assert.equal(await strips.last().evaluate(node => node.scrollLeft), 0);
  await button(page, 'Вперёд · Место').click();
  assert((await strips.last().evaluate(node => node.scrollLeft)) > 0);
  await button(page, 'place-2').press('ArrowRight');
  assert(await button(page, 'place-3').evaluate(node => node === document.activeElement));
  await select(page, 'place-3');
  await button(page, 'Только образ').click();
  const object = await equalPixels(page, canvas);
  await button(page, 'Только место').click();
  assert.notEqual(await equalPixels(page, canvas), object);
  await button(page, 'Вместе').click();
  await button(page, 'Добавить слой').evaluate(node => node.scrollIntoView({ block: 'center' }));
  await button(page, 'Добавить слой').click();
  await button(page, 'Отмена').waitFor();
  await rows(page).first().locator('input[type=file]').setInputFiles(testPhoto(data.object));
  await button(page, 'Слой 2').waitFor();
  await button(page, 'Убрать фон').click();
  await button(page, 'Слой 1').click();
  assert.equal(await page.getByLabel('Поворот', { exact: true }).inputValue(), '1');
  await button(page, 'Слой 2').click();
  await button(page, 'Убрать слой').click();
  await button(page, 'Слой 2').waitFor({ state: 'detached' });
  await page.getByLabel('Значение', { exact: true }).selectOption({ index: 1 });
  await page.waitForFunction(() => document.querySelector('.image-row input').value === 'sense-b');
  await images(page).nth(1).waitFor();
  // A hint only starts a new search. It must not replay a clipboard event
  // after the user has replaced the pasted photo with another picture.
  await localTransfer(rows(page).first(), 'paste', data.alternate);
  await rows(page).first().getByRole('button', { name: 'Моё фото' }).waitFor();
  await select(page, 'object-2');
  const beforeHints = await equalPixels(page, canvas);
  await page.locator('.memory-hints summary').click();
  await button(page, 'sound').click();
  await page.waitForFunction(() => document.querySelector('.image-row input').value === 'sound');
  await button(page, 'action').click();
  await page.waitForFunction(() => document.querySelector('.image-row input').value === 'action');
  await button(page, 'object-3').waitFor();
  assert.equal(await equalPixels(page, canvas), beforeHints, 'A hint restored the old clipboard photo');
  assert.equal(await button(page, 'object-2').getAttribute('aria-pressed'), 'true');
  await page.getByLabel('Своя подсказка').fill('Подсказка на оборот');
  await button(page, 'Моё местоположение').click();
  await page.locator('.location [role=status]').getByText(/вручную/).waitFor();
  const location = rows(page).last();
  await localTransfer(location, 'drop', data.place);
  await location.getByRole('button', { name: 'Моё фото' }).waitFor();
  await location.locator('input[type=file]').setInputFiles(testPhoto(Buffer.from('invalid')));
  await location.getByText(/повреждена/).waitFor();
  await page.getByLabel('Запрос «Место»').fill('empty');
  await button(page, 'Найти · Место').click();
  await location.getByText(/Ничего не найдено/).waitFor();
  await page.getByLabel('Запрос «Место»').fill('offline');
  await button(page, 'Найти · Место').click();
  await location.getByText(/соединение/).waitFor();
  await page.getByLabel('Запрос «Место»').fill('timeout');
  await button(page, 'Найти · Место').click();
  await location.getByText(/Поиск недоступен/).waitFor();
  assert(await location.getByRole('button', { name: 'Моё фото' }).isVisible());
  await page.getByLabel('Запрос «Место»').fill('limited');
  await button(page, 'Найти · Место').click();
  await location.getByText(/через минуту/).waitFor();
  assert.equal(data.requests.filter(r => r.input?.query === 'limited').length, 1);
  const beforeRetry = await equalPixels(page, canvas);
  await page.getByLabel('Запрос «Место»').fill('quota');
  await button(page, 'Найти · Место').click();
  await button(page, 'quota-0').scrollIntoViewIfNeeded();
  await location.getByText(/через минуту/).waitFor();
  assert(data.requests.some(r => r.thumbnail && r.pathname.includes('/quota-')));
  assert.equal(await equalPixels(page, canvas), beforeRetry);
  await page.getByLabel('Запрос «Место»').fill('retry');
  await button(page, 'Найти · Место').click();
  await location.getByText(/Поиск недоступен/).waitFor();
  await button(page, 'Найти · Место').click();
  await button(page, 'place-0').waitFor();
  assert.equal(await equalPixels(page, canvas), beforeRetry);
  assert(await location.getByRole('button', { name: 'Моё фото' }).isVisible());
  const imageRow = rows(page).first();
  if (mobile) await button(page, 'Монтаж').click();
  await localTransfer(imageRow, 'paste', data.alternate);
  await imageRow.getByRole('button', { name: 'Моё фото' }).waitFor();
  await button(page, 'Убрать фон').click();
  await scene(page).scrollIntoViewIfNeeded();
  assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth &&
    document.querySelector('dialog').scrollWidth <= document.querySelector('dialog').clientWidth));
  await page.screenshot({ path: directory + '/' + name + '-edit.png' });
  const saved = await equalPixels(page, canvas);
  await button(page, 'Запомнить').click();
  assert(!await page.locator('.practice .meaning').count());
  await button(page, 'Подсказка').click();
  await page.getByText('Подсказка на оборот', { exact: true }).waitFor();
  await button(page, 'Перевернуть').click();
  assert.equal(await equalPixels(page, '.practice canvas'), saved);
  await page.screenshot({ path: directory + '/' + name + '-answer.png' });
  await button(page, 'Ещё попытка').click();
  await button(page, 'Перевернуть').click();
  await button(page, 'Закрыть ассоциацию').click();
  await button(page, 'Открыть ассоциацию').click();
  await scene(page).waitFor();
  assert.equal(await equalPixels(page, canvas), saved);
  await page.getByLabel('Запрос «Образ»').fill('late');
  await button(page, 'Найти · Образ').click();
  await button(page, 'late-0').waitFor();
  await button(page, 'late-0').click();
  await page.waitForFunction(() => document.querySelector('[title="late-0"]').getAttribute('aria-busy') === 'true');
  assert(await button(page, 'Запомнить').isDisabled(), 'The previous photo must not be confirmed during a replacement');
  await button(page, 'Сбросить').click();
  await rows(page).first().getByRole('button', { name: 'Моё фото' }).waitFor({ state: 'detached' });
  data.finishLate();
  await page.waitForFunction(() => window.lateReturned);
  assert.equal(await page.locator('[title="late-0"]').count(), 0);
  if (mobile) await button(page, 'Монтаж').click();
  await button(page, 'Без картинки').click();
  await button(page, 'Запомнить').click();
  assert.equal(await button(page, 'Подсказка').count(), 0);
  await button(page, 'Перевернуть').click();
  assert.equal(await page.locator('.practice canvas').count(), 0);
  await button(page, 'Закрыть ассоциацию').click();
  await button(page, 'Закрыть перевод').click();
  await button(page, 'Перевести').click();
  await button(page, 'Создать ассоциацию').waitFor();
  await button(page, 'История переводов').click();
  assert.equal(await page.locator('.history-entry').count(), 2);
  const second = await page.context().newPage();
  await second.goto(page.url());
  await button(second, 'История переводов').click();
  assert.equal(await second.locator('.history-entry').count(), 0);
  await second.close();
  await page.locator('.history-entry').last().click();
  await button(page, 'Открыть ассоциацию').waitFor();
  await button(page, 'Закрыть перевод').click();
  await button(page, 'Попробовать с pillow').click();
  await page.getByRole('dialog').waitFor();
  assert.equal(await page.locator('.sense strong').innerText(), 'pillow');
  for (const kind of ['object', 'place']) {
    await page.locator('.image-row[data-kind=' + kind + '] .tile[data-origin=example][aria-pressed=true]').waitFor();
  }
  if (!mobile) {
    await page.setViewportSize({ width: 1366, height: 683 });
    await page.locator('dialog').evaluate(dialog => { dialog.scrollTop = 0; });
    const bottom = await images(page).last().boundingBox();
    const footer = await page.locator('.memory-footer').boundingBox();
    assert(bottom && footer && bottom.y + bottom.height <= footer.y,
      'Both rows must be visible above the action in short laptop windows');
    await page.setViewportSize({ width: 1440, height: 960 });
  }
  // The fix is synthetic. Merely requesting it must not start a search.
  await page.evaluate(() => {
    navigator.geolocation.getCurrentPosition = resolve => resolve({
      coords: { latitude: 33.43215, longitude: -30.22925, accuracy: 7 }, timestamp: Date.now(),
    });
  });
  const placeSearches = () => data.requests.filter(r => r.pathname === '/api/images' && r.input.kind === 'place');
  const previous = placeSearches().length;
  const label = page.getByLabel('Название места');
  const locate = button(page, 'Моё местоположение');
  await locate.click();
  await label.fill('Cafe near the station');
  assert.equal(placeSearches().length, previous);
  const sent = page.waitForRequest(request => request.url().endsWith('/api/images')
    && request.postDataJSON().query === 'Cafe near the station');
  await Promise.all([sent, button(page, 'Найти по названию').click()]);
  await rows(page).last().locator('[data-origin=search][aria-pressed=true]').waitFor();
  assert.equal(placeSearches().length, previous + 1);
  await page.keyboard.press('Escape');
  await page.getByRole('dialog').waitFor({ state: 'detached' });
  await button(page, 'Попробовать с pillow').click();
  await locate.click();
  assert.equal(await label.inputValue(), 'Cafe near the station');
  await button(page, 'Забыть места').click();
  await locate.click();
  assert.equal(await label.inputValue(), '');
  const browserData = await page.evaluate(() => [Object.entries(localStorage), Object.entries(sessionStorage), location.href]);
  assert.doesNotMatch(JSON.stringify([data.requests, browserData]), /33\.432|-30\.229/);
  assert.doesNotMatch(JSON.stringify(browserData), /Cafe near the station/);
  await page.keyboard.press('Escape');
  await page.getByRole('dialog').waitFor({ state: 'detached' });
  assert(data.requests.every(({ pathname, input }) => {
    if (pathname.startsWith('/api/media/')) return input === null;
    const fields = { '/api/translate': ['text'], '/api/images': ['kind', 'page', 'query'], '/api/associations': ['meaning', 'pos', 'word'] };
    return JSON.stringify(Object.keys(input).sort()) === JSON.stringify(fields[pathname]);
  }));
  report.checks.push({ name, mobile, requests: data.requests.length, stale: true, saved, conflictingTabs: false, location: 'confirmed and forgotten' });
}

async function liveScene(page, name) {
  const requests = [];
  const media = [];
  const search = [];
  page.on('request', request => {
    if (new URL(request.url()).pathname.endsWith('/api/images')) requests.push(request.postDataJSON().kind);
  });
  page.on('response', response => {
    const url = new URL(response.url());
    if (url.pathname.endsWith('/api/images')) {
      const { query, kind } = response.request().postDataJSON();
      search.push({ kind, query, status: response.status() });
    } else if (url.pathname.includes('/api/media/')) {
      media.push({ thumbnail: !!url.search, status: response.status() });
    }
  });
  const evidence = { name, media, search };
  report.checks.push(evidence);
  await translate(page, 'goose');
  assert.deepEqual(requests, []);
  evidence.translation = await page.locator('.translation').innerText();
  assert.match(evidence.translation, /гус[ья]/i);
  await open(page);
  for (const kind of ['object', 'place']) {
    const row = page.locator('.image-row[data-kind=' + kind + ']');
    const tile = row.locator('.tile[data-origin=search]').filter({ has: page.locator('img') }).first();
    const retry = row.getByText(/Поиск недоступен/);
    await tile.or(retry).first().waitFor({ timeout: 35_000 });
    if (await retry.isVisible()) await button(page, kind === 'object' ? 'Найти · Образ' : 'Найти · Место').click();
    await tile.waitFor({ timeout: 35_000 });
    const full = page.waitForResponse(response => {
      const url = new URL(response.url());
      return url.pathname.includes('/api/media/') && !url.search;
    }, { timeout: 20_000 });
    const [image] = await Promise.all([full, tile.click()]);
    assert.equal(await image.finished(), null);
    const buffered = (await image.body()).length;
    const size = Number(image.headers()['content-length']);
    // Chromium can discard a response body after handing the blob to the
    // canvas. Accept its network byte counter only with an exact length match.
    const transferred = (await image.request().sizes()).responseBodySize;
    const bytes = buffered || (transferred === size ? transferred : 0);
    assert(image.ok() && /^image\/(jpeg|png|webp)$/.test(image.headers()['content-type']), 'Full remote ' + kind + ' response ' + image.status());
    assert(bytes > 100 && (!size || bytes === size), kind + ' body ' + buffered + ', expected ' + size + ', transferred ' + transferred);
    evidence[kind + 'Bytes'] = bytes;
    evidence[kind + 'Measurement'] = buffered ? 'body' : 'network';
    await row.locator('.tile[data-origin=search][aria-pressed=true]').waitFor({ timeout: 15_000 });
  }
  assert(requests.includes('object') && requests.includes('place'));
  const chosen = await images(page).evaluateAll(tiles => tiles.map(tile => tile.title));
  assert.equal(chosen.length, 2);
  const license = await page.locator('.row-status a').allTextContents();
  assert.equal(license.length, 2);
  await page.screenshot({ path: directory + '/' + name + '-live.png' });
  const before = await equalPixels(page, '.preview canvas');
  await button(page, 'Запомнить').click();
  await button(page, 'Перевернуть').click();
  assert.equal(await equalPixels(page, '.practice canvas'), before);
  Object.assign(evidence, { chosen, license, before });
}

try {
  for (const path of ['', 'site/']) {
    for (const mobile of live ? [process.argv.includes('--mobile')] : [false, true]) {
      if (process.argv.includes('--mobile') && !mobile) continue;
      const name = (path ? 'site' : 'web') + (mobile ? '-mobile' : '-desktop');
      const context = await browser.newContext({
        viewport: mobile ? { width: 390, height: 844 } : { width: 1440, height: 960 },
        hasTouch: mobile, reducedMotion: 'reduce', colorScheme: mobile ? 'dark' : 'light',
      });
      const page = await context.newPage();
      page.setDefaultTimeout(7500);
      await page.addInitScript(() => {
        window.addEventListener('securitypolicyviolation', event => {
          throw new Error('CSP violation: ' + event.effectiveDirective);
        });
      });
      page.on('pageerror', error => report.errors.push(error.message));
      page.on('download', () => report.errors.push('Unexpected download'));
      page.on('request', request => {
        if (new URL(request.url()).origin !== base.origin && !request.url().startsWith('blob:')) report.errors.push('External request');
      });
      if (!live) {
        await page.goto(new URL(path + '#remember', base).href);
        await page.evaluate(() => document.fonts.ready);
        await page.waitForFunction(() => {
          const guide = document.getElementById('remember')?.getBoundingClientRect();
          return guide && guide.top >= 0 && guide.top < innerHeight / 3;
        });
        const exercise = await button(page, 'Попробовать с pillow').boundingBox();
        assert(exercise && exercise.y >= 0 && exercise.y + exercise.height <= page.viewportSize().height,
          'The exercise button must be visible when opening a direct link');
      }
      await page.goto(new URL(path, base).href);
      const data = live ? null : await fixture(page);
      await page.reload();
      await page.evaluate(() => document.fonts.ready);
      assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      try {
        if (live) await liveScene(page, name);
        else await checkScene(page, data, name, mobile);
      } catch (error) {
        report.errors.push(name + ': ' + error.message);
        await page.screenshot({ path: directory + '/' + name + '-failed.png' });
        console.error(name, await page.locator('dialog').allTextContents());
        throw error;
      }
      await context.close();
    }
  }
  assert.deepEqual(report.errors, []);
  completed = true;
} finally {
  await browser.close();
  await writeFile(directory + (completed ? '/report.json' : '/failed.json'), JSON.stringify(report, null, 2));
}
console.log(JSON.stringify(report));
