import { apiUrl } from './api';
import { exampleFor } from './memory-examples';

export type Kind = 'object' | 'place';
export interface Item {
  id: string;
  title: string;
  source: string;
  license: string;
  author: string;
}
export interface Suggestions {
  synonyms: string[];
  related: string[];
  sounds: string[];
  actions: string[];
}
export interface ImagePage { items: Item[]; more: boolean }

export class SearchLimitError extends Error {
  constructor() {
    super('Слишком много запросов. Повторите через минуту или выберите своё фото.');
  }
}

// Two rows share two slots. A thumbnail never jumps ahead of an explicit choice.
const waiters: (() => void)[] = [];
let active = 0;
async function request<T>(
  path: string, signal: AbortSignal, read: (response: Response) => Promise<T>,
  body?: object, preview = false,
) {
  if (active >= 2) {
    await new Promise<void>(resolve => preview ? waiters.push(resolve) : waiters.unshift(resolve));
  } else {
    active++;
  }
  try {
    signal.throwIfAborted();
    const options: RequestInit = {
      method: body ? 'POST' : 'GET',
      headers: body ? { 'Content-Type': 'application/json' } : {},
      body: body && JSON.stringify(body),
      signal: AbortSignal.any([signal, AbortSignal.timeout(12_000)]),
      cache: 'no-store', credentials: 'omit', referrerPolicy: 'no-referrer',
    };
    let response = await fetch(apiUrl(path), options);
    const seconds = Number(response.headers.get('Retry-After'));
    if (response.status === 503 && seconds > 0 && seconds <= 3) {
      await new Promise(resolve => setTimeout(resolve, seconds * 1000));
      signal.throwIfAborted();
      response = await fetch(apiUrl(path), options);
    }
    if (response.status === 404) throw new Error('Ссылка устарела. Повторите поиск.');
    if (response.status === 429) throw new SearchLimitError();
    if (response.status === 503) throw new Error('Поиск занят. Попробуйте позже или выберите своё фото.');
    if (!response.ok) throw new Error('Поиск недоступен. Повторите запрос или выберите своё фото.');
    return await read(response);
  } catch (error) {
    if (error instanceof TypeError || error instanceof DOMException) {
      throw new Error('Проверьте соединение и повторите поиск.');
    }
    throw error;
  } finally {
    const next = waiters.shift();
    if (next) next();
    else active--;
  }
}

export function suggest(word: string, meaning: string, pos: string, signal: AbortSignal) {
  return request<Suggestions>('associations', signal, async response => {
    const value = await response.json() as Suggestions;
    for (const list of [value.synonyms, value.related, value.sounds, value.actions]) {
      if (!Array.isArray(list) || !list.every(item => typeof item === 'string')) throw new Error('Подсказки недоступны.');
    }
    return value;
  }, { word, meaning, pos });
}

export function searchImages(query: string, kind: Kind, page: number, signal: AbortSignal) {
  return request<ImagePage>('images', signal, async response => {
    const value = await response.json() as ImagePage;
    if (typeof value.more !== 'boolean' || !Array.isArray(value.items) || !value.items.every(item =>
      /^[a-z0-9][a-z0-9._:-]{0,127}$/i.test(item.id) && typeof item.title === 'string'
      && typeof item.license === 'string' && typeof item.author === 'string'
      && typeof item.source === 'string' && item.source.startsWith('https://')
    )) throw new Error('Не удалось прочитать результаты поиска.');
    return value;
  }, { query, kind, page });
}

function getMedia(id: string, thumbnail: boolean, signal: AbortSignal) {
  const example = exampleFor(id);
  if (example) return fetch(example.url, { signal, credentials: 'omit' }).then(response => {
    if (!response.ok) throw new Error('Фотография для примера недоступна.');
    return response.blob();
  });
  const path = 'media/' + encodeURIComponent(id) + (thumbnail ? '?thumbnail=true' : '');
  return request(path, signal, response => response.blob(), undefined, thumbnail);
}

// Each mounted row owns a small cache of public media. It dies with the row on
// reset, sense change or close. Private photos never go through this path.
export class RowMedia {
  private readonly blobs = new Map<string, Blob>();
  private bytes = 0;

  forget(id: string, thumbnail: boolean) {
    const key = (thumbnail ? 'small:' : 'full:') + id;
    this.bytes -= this.blobs.get(key)?.size ?? 0;
    this.blobs.delete(key);
  }

  async load(id: string, thumbnail: boolean, signal: AbortSignal) {
    signal.throwIfAborted();
    const key = (thumbnail ? 'small:' : 'full:') + id;
    const cached = this.blobs.get(key);
    if (cached) {
      this.blobs.delete(key);
      this.blobs.set(key, cached);
      return cached;
    }
    const blob = await getMedia(id, thumbnail, signal);
    signal.throwIfAborted();
    if (blob.size && blob.size <= 5 * 1024 * 1024) {
      this.forget(id, thumbnail);
      this.blobs.set(key, blob);
      this.bytes += blob.size;
      while (this.blobs.size > 48 || this.bytes > 6 * 1024 * 1024) {
        const oldest = this.blobs.entries().next().value;
        if (!oldest) break;
        this.bytes -= oldest[1].size;
        this.blobs.delete(oldest[0]);
      }
    }
    return blob;
  }
}
