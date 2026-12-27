import { useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent, type PointerEvent } from 'react';
import { Plus, X, ChevronLeft, ChevronRight, ImagePlus, Search } from 'lucide-react';
import { Button } from './ui/button';
import { RowMedia, SearchLimitError, searchImages, type Item, type Kind } from '@/lib/memory-api';
import { exampleFor, starterItems } from '@/lib/memory-examples';
import { decodeImage, type Layer } from '@/lib/scene';

interface Props {
  kind: Kind;
  withExamples?: boolean;
  requestedQuery?: { name: string };
  onQuery?: (query: string) => void;
  initial: string;
  layer?: Layer;
  onChoose: (image: HTMLCanvasElement, item: Item | undefined, automatic: boolean) => void;
  onManualLoad: (pending: boolean) => void;
  onFocus: () => void;
  pasted?: File;
  addLayer?: () => void;
  adding?: boolean;
}

function Thumbnail({ item, media, onLimit }: { item: Item; media: RowMedia; onLimit: (message: string) => void }) {
  const [url, setUrl] = useState('');
  const [failed, setFailed] = useState(false);
  const marker = useRef<HTMLSpanElement>(null);
  useEffect(() => {
    const request = new AbortController();
    const reader = new FileReader();
    const fail = (error?: unknown) => {
      if (request.signal.aborted) return;
      media.forget(item.id, true);
      if (error instanceof SearchLimitError) onLimit(error.message);
      setFailed(true);
    };
    reader.onerror = fail;
    reader.onload = () => {
      if (typeof reader.result !== 'string') return fail();
      if (!request.signal.aborted) setUrl(reader.result);
    };
    const observer = new IntersectionObserver(([entry]) => {
      if (!entry?.isIntersecting) return;
      observer.disconnect();
      const example = exampleFor(item.id);
      if (example) return setUrl(example.url);
      void media.load(item.id, true, request.signal).then(blob => {
        if (request.signal.aborted) return;
        // The shared ingress permits only same-origin images and data: URLs.
        // Keep full-size photos in the canvas path and bound each preview.
        if (!/^image\/(jpeg|png|webp)$/.test(blob.type) || !blob.size || blob.size > 512 * 1024) return fail();
        reader.readAsDataURL(blob);
      }).catch(fail);
    });
    if (marker.current) observer.observe(marker.current);
    return () => {
      observer.disconnect();
      request.abort();
      reader.abort();
    };
  }, [item.id, media, onLimit]);
  if (failed) return <span>Повторить</span>;
  return url ? <img src={url} alt="" draggable={false} onError={() => {
    media.forget(item.id, true);
    setFailed(true);
  }} /> : <span ref={marker}>Загрузка…</span>;
}

function LocalPhoto({ image }: { image: HTMLCanvasElement }) {
  const preview = useRef<HTMLCanvasElement>(null);
  useLayoutEffect(() => {
    const context = preview.current?.getContext('2d');
    if (!context) return;
    const scale = Math.max(120 / image.width, 80 / image.height);
    const width = scale * image.width;
    const height = scale * image.height;
    context.drawImage(image, (120 - width) / 2, (80 - height) / 2, width, height);
  }, [image]);
  return <canvas aria-hidden="true" ref={preview} width={120} height={80} />;
}

function message(error: unknown) {
  return error instanceof Error ? error.message : 'Не удалось загрузить изображение.';
}

export function ImageRow({ kind, withExamples, initial, requestedQuery, onQuery, layer, onChoose, onManualLoad, onFocus, pasted, addLayer, adding }: Props) {
  const name = kind === 'object' ? 'Образ' : 'Место';
  const [query, setQuery] = useState(initial);
  const [media] = useState(() => new RowMedia());
  const [items, setItems] = useState<Item[]>([]);
  const [page, setPage] = useState(0);
  const [more, setMore] = useState(false);
  const [loading, setLoading] = useState(false);
  const [pending, setPending] = useState('');
  const [error, setError] = useState('');
  const [selectionError, setSelectionError] = useState('');
  const [previewError, setPreviewError] = useState('');
  const row = useRef<HTMLDivElement>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const search = useRef<AbortController | null>(null);
  const selection = useRef<AbortController | null>(null);
  const lastQuery = useRef('');
  const hasSelection = useRef(Boolean(layer));
  const edited = useRef(false);
  const drag = useRef<{ x: number; left: number; moved: boolean } | null>(null);
  const choose = useRef(onChoose);
  choose.current = onChoose;

  async function pick(candidates: (Item | File)[], automatic = false) {
    selection.current?.abort();
    const request = new AbortController();
    selection.current = request;
    setSelectionError('');
    onManualLoad(!automatic);
    if (!automatic) {
      edited.current = true;
      hasSelection.current = true;
    }
    for (const candidate of candidates) {
      const item = candidate instanceof File ? undefined : candidate;
      setPending(item?.id ?? 'photo');
      try {
        const blob = candidate instanceof File ? candidate : await media.load(candidate.id, false, request.signal);
        const image = await decodeImage(blob);
        if (request.signal.aborted) return;
        hasSelection.current = true;
        choose.current(image, item, automatic);
        if (!automatic) setPreviewError('');
        setPending('');
        onManualLoad(false);
        return;
      } catch (error) {
        if (request.signal.aborted) return;
        if (item) media.forget(item.id, false);
        if (error instanceof SearchLimitError) {
          setSelectionError(error.message);
          break;
        }
        if (candidate === candidates.at(-1)) setSelectionError(message(error));
      }
    }
    setPending('');
    onManualLoad(false);
  }

  async function run(value: string, next = 1) {
    const term = value.trim();
    if (!term) return;
    search.current?.abort();
    const request = new AbortController();
    search.current = request;
    const starters = next === 1 && withExamples ? starterItems(term, kind) : [];
    if (next === 1) {
      selection.current?.abort();
      setPending('');
      onManualLoad(false);
      setSelectionError('');
      setPreviewError('');
      setItems(starters);
      setPage(0);
      setMore(false);
      lastQuery.current = term;
      onQuery?.(term);
    }
    // Show an attributed pair while search is in flight. A manual selection wins,
    // even if the two rows, network and local image decode finish out of order.
    const suggested = starters.length && !hasSelection.current ? pick(starters, true) : undefined;
    setLoading(true);
    setError('');
    try {
      const result = await searchImages(term, kind, next, request.signal);
      if (request.signal.aborted) return;
      setItems(previous => [...previous, ...result.items.filter(item => !previous.some(old => old.id === item.id || old.source === item.source))]);
      setPage(next);
      setMore(result.more);
      await suggested;
      if (!request.signal.aborted && !hasSelection.current && result.items.length) void pick(result.items, true);
    } catch (error) {
      if (!request.signal.aborted) setError(message(error));
    } finally {
      if (!request.signal.aborted) setLoading(false);
    }
  }

  useEffect(() => {
    if (initial && !edited.current) {
      setQuery(initial);
      void run(initial);
    }
  }, [initial]);
  useEffect(() => {
    if (!requestedQuery) return;
    edited.current = true;
    // Choosing a known place can replace a sample backdrop. A new search
    // for a hint must leave the current object (and its edits) in place.
    if (kind === 'place' && exampleFor(layer?.item?.id)) hasSelection.current = false;
    setQuery(requestedQuery.name);
    void run(requestedQuery.name);
  }, [requestedQuery]);
  useEffect(() => {
    return () => { search.current?.abort(); selection.current?.abort(); };
  }, []);
  useEffect(() => {
    if (pasted) void pick([pasted]);
  }, [pasted]);

  function scroll(direction: number) {
    const rail = row.current;
    if (rail) rail.scrollBy({ left: direction * rail.clientWidth * 0.8 });
  }

  function onKey(event: KeyboardEvent<HTMLDivElement>) {
    const delta = event.key === 'ArrowRight' ? 1 : event.key === 'ArrowLeft' ? -1 : 0;
    if (!delta) return;
    event.preventDefault();
    const tiles = Array.from(event.currentTarget.querySelectorAll('button'));
    const index = tiles.findIndex(tile => tile === event.target);
    tiles[Math.max(0, Math.min(tiles.length - 1, index + delta))]?.focus();
  }

  function move(event: PointerEvent<HTMLDivElement>) {
    const start = drag.current;
    if (!start || !event.buttons) return;
    const dx = event.clientX - start.x;
    if (!start.moved && Math.abs(dx) < 7) return;
    start.moved = true;
    event.currentTarget.setPointerCapture(event.pointerId);
    event.currentTarget.scrollLeft = start.left - dx;
  }

  return <section className="image-row" data-kind={kind} aria-label={name}
    onDragOver={event => event.preventDefault()} onDrop={event => {
      event.preventDefault();
      const file = event.dataTransfer.files[0];
      if (file) void pick([file]);
    }}>
    <div className="row-header">
      <h3>{name}</h3>
      <form onSubmit={event => { event.preventDefault(); edited.current = true; void run(query); }}>
        <input aria-label={`Запрос «${name}»`} value={query} maxLength={200}
          placeholder={kind === 'place' ? 'Название места или ракурс' : 'Что представить?'}
          onChange={event => { edited.current = true; setQuery(event.target.value); }} />
        <Button size="icon" variant="ghost" type="submit" disabled={!query.trim()} aria-label={`Найти · ${name}`}>
          <Search aria-hidden="true" />
        </Button>
      </form>
      <input ref={fileInput} hidden type="file" accept="image/jpeg,image/png,image/webp" onChange={event => {
        const file = event.currentTarget.files?.[0];
        if (file) void pick([file]);
        event.currentTarget.value = '';
      }} />
      <Button size="sm" variant="outline" aria-label={`Своё фото · ${name}`} onClick={() => fileInput.current?.click()}>
        <ImagePlus aria-hidden="true" /><span>Своё фото</span>
      </Button>
      {addLayer && <Button size="sm" variant="outline" aria-pressed={adding}
        aria-label={adding ? 'Отмена' : 'Добавить слой'} onClick={() => { onFocus(); addLayer(); }}>
        {adding ? <X aria-hidden="true" /> : <Plus aria-hidden="true" />}
        <span>{adding ? 'Отмена' : 'Добавить слой'}</span>
      </Button>}
    </div>
    {(items.length > 0 || layer) && <div className="rail">
      <Button size="icon" variant="ghost" aria-label={`Назад · ${name}`} onClick={() => scroll(-1)}><ChevronLeft aria-hidden="true" /></Button>
      <div className="strip" ref={row} onKeyDown={onKey}
        onPointerDown={event => {
          drag.current = event.pointerType === 'mouse' ? { x: event.clientX, left: event.currentTarget.scrollLeft, moved: false } : null;
        }}
        onPointerMove={move}
        onPointerCancel={() => { drag.current = null; }}
        onClickCapture={event => { if (drag.current?.moved && event.detail) event.stopPropagation(); }}>
        {layer && !items.some(item => item.id === layer.item?.id) &&
          <button className="tile" aria-pressed="true" aria-label={layer.item?.title ?? 'Моё фото'} onClick={onFocus}>
            <LocalPhoto image={layer.image} />
          </button>}
        {items.map(item => <button key={item.id} className="tile" aria-pressed={layer?.item?.id === item.id}
          data-origin={exampleFor(item.id) ? 'example' : 'search'}
          aria-label={item.title} title={item.title} aria-busy={pending === item.id} onClick={() => void pick([item])}>
          {layer?.item?.id === item.id ? <LocalPhoto image={layer.image} /> : <Thumbnail item={item} media={media} onLimit={setPreviewError} />}
        </button>)}
        {more && <button className="tile" disabled={loading} onClick={() => void run(lastQuery.current, page + 1)}>Ещё</button>}
      </div>
      <Button size="icon" variant="ghost" aria-label={`Вперёд · ${name}`} onClick={() => scroll(1)}><ChevronRight aria-hidden="true" /></Button>
    </div>}
    <div className="row-status" role="status">
      {adding && <span>Выберите картинку для нового слоя.</span>}
      {kind === 'place' && lastQuery.current === 'cafe interior' && (!layer || layer.item) && <span>Кафе · пример</span>}
      {kind === 'place' && lastQuery.current === 'bedroom' && (!layer || layer.item) && <span>Спальня · пример</span>}
      {kind === 'object' && exampleFor(layer?.item?.id) && <span>Пример · фон убран</span>}
      {kind === 'object' && layer?.item && !exampleFor(layer.item.id) && layer.image !== layer.original &&
        <span>Фон изменён · можно вернуть</span>}
      {error || selectionError || previewError || (loading ? 'Ищем…' : pending ? 'Загружаем изображение…' : page && !items.length ? 'Ничего не найдено. Измените запрос.' : '')}
      {layer?.item && <a href={layer.item.source} rel="noreferrer" target="_blank">
        {[layer.item.author, layer.item.license].filter(Boolean).join(' · ')} ↗
      </a>}
      {!layer && !loading && !pending && !error && !selectionError && !page && kind === 'place' && 'Укажите знакомое место или добавьте фото.'}
    </div>
  </section>;
}
