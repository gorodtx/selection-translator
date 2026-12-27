import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { MapPin, X } from 'lucide-react';
import { Button } from './ui/button';
import { usableFix, type Fix, type LocalPlaces } from '@/lib/places';
import { ImageRow } from './image-row';
import { SceneEditor } from './scene-editor';
import type { Translation } from '@/lib/api';
import { suggest, type Item, type Kind, type Suggestions } from '@/lib/memory-api';
import { canvas, draw, isolateSubject, replaceLayer, selectedLayer, updateLayer, visible, type Card, type Scene } from '@/lib/scene';
import './memory.css';

interface Props {
  result: Pick<Translation, 'original' | 'translation' | 'lexical'>;
  lesson?: boolean;
  places: LocalPlaces;
  saved?: Card;
  onSave: (card: Card) => void;
  onReset: () => void;
  onClose: () => void;
}

interface Sense { meaning: string; pos: string }
type Step = 'edit' | 'question' | 'answer';

function Practice({ word, card, step, onStep }: {
  word: string; card: Card; step: Step; onStep: (step: Step) => void;
}) {
  const preview = useRef<HTMLCanvasElement>(null);
  const [hint, setHint] = useState(false);
  useLayoutEffect(() => {
    if (preview.current) preview.current.getContext('2d')?.drawImage(card.preview, 0, 0);
  }, [step, card]);
  return <section className="practice" aria-label="Повторение">
    <p className="practice-word" lang="en">{word}</p>
    {step === 'question' ? <>
      <p>Вспомните значение и сцену.</p>
      {hint && <p role="status">{card.hint}</p>}
      <div className="tools-line">
        {!hint && card.hint && <Button variant="outline" onClick={() => setHint(true)}>Подсказка</Button>}
        <Button autoFocus onClick={() => onStep('answer')}>Перевернуть</Button>
      </div>
    </> : <>
      <p className="meaning">{card.meaning}</p>
      {card.scene.mode !== 'text' && <canvas ref={preview} width={card.preview.width} height={card.preview.height} aria-label="Сохранённая сцена" />}
      <div className="tools-line">
        <Button variant="outline" onClick={() => onStep('edit')}>Изменить</Button>
        <Button autoFocus onClick={() => { setHint(false); onStep('question'); }}>Ещё попытка</Button>
      </div>
    </>}
  </section>;
}

function Location({ places, onChoose }: { places: LocalPlaces; onChoose: (place: { name: string }) => void }) {
  const [status, setStatus] = useState('');
  const [pending, setPending] = useState(false);
  const [fix, setFix] = useState<Fix | null>(null);
  const [name, setName] = useState('');
  const life = useRef(0);
  useEffect(() => () => { life.current++; }, []);
  function locate() {
    if (!navigator.geolocation) {
      setStatus('Геопозиция недоступна. Укажите место вручную.');
      return;
    }
    const id = ++life.current;
    setFix(null);
    setPending(true);
    navigator.geolocation.getCurrentPosition(position => {
      if (id !== life.current) return;
      setPending(false);
      const location = usableFix(position);
      if (!location) {
        setStatus('Геопозиция устарела или неточна. Укажите место вручную.');
        return;
      }
      const known = places.nearest(location);
      setFix(location);
      setName(known);
      setStatus(known ? 'Здесь уже есть ваше место. Проверьте название.' : 'Как называется это место? Координаты останутся во вкладке.');
    }, () => {
      if (id !== life.current) return;
      setPending(false);
      setStatus('Не удалось определить место. Введите название вручную.');
    }, { timeout: 8000, maximumAge: 0 });
  }
  return <div className="location">
    <Button size="sm" variant="ghost" disabled={pending} onClick={locate}><MapPin aria-hidden="true" />{pending ? 'Определяем…' : 'Моё местоположение'}</Button>
    <span role="status">{pending ? 'Ищем знакомое место…' : status || 'Координаты остаются в этой вкладке.'}</span>
    {fix && <form className="place-name" onSubmit={event => {
      event.preventDefault();
      const label = name.trim();
      if (!label) return;
      places.remember(fix, label);
      setFix(null);
      setStatus('В следующий раз подставим название, пока открыта вкладка.');
      onChoose({ name: label });
    }}>
      <label>Название места<input value={name} onChange={event => setName(event.target.value)}
        placeholder="Например, кафе на Невском" maxLength={200} /></label>
      <Button size="sm" type="submit" disabled={!name.trim()}>Найти по названию</Button>
      <small>В поиск уйдёт только название. Чтобы сменить свой снимок, выберите фото из ряда «Место».</small>
    </form>}
    {places.count > 0 && <Button variant="ghost" size="sm" onClick={() => {
      life.current++;
      setPending(false);
      setName('');
      setFix(null);
      places.clear();
      setStatus('Запомненные места удалены.');
    }}>Забыть места</Button>}
  </div>;
}

function Editor({ word, sense, places, ambiguous, saved, onSave }: {
  word: string; sense: Sense; places: LocalPlaces; ambiguous: boolean; saved?: Card; onSave: (card: Card) => void;
}) {
  const [scene, setScene] = useState<Scene>(saved?.scene ?? { mode: 'both', objects: [], index: 0 });
  const [past, setPast] = useState<Scene[]>([]);
  const [future, setFuture] = useState<Scene[]>([]);
  const [active, setActive] = useState<Kind>('object');
  const [pasted, setPasted] = useState<{ file: File; kind: Kind }>();
  const [suggestions, setSuggestions] = useState<Suggestions>();
  const [hint, setHint] = useState(saved?.hint ?? '');
  const [search, setSearch] = useState(ambiguous ? '' : word);
  const [requestedObject, setRequestedObject] = useState<{ name: string }>();
  const [loadingObject, setLoadingObject] = useState(false);
  const [loadingPlace, setLoadingPlace] = useState(false);
  const [adding, setAdding] = useState(false);
  const exampleWord = word.toLowerCase();
  const withExamples = !ambiguous && ['goose', 'pillow'].includes(exampleWord);
  const initialPlace = saved?.placeQuery ?? (exampleWord === 'pillow' ? 'bedroom' : 'cafe interior');
  const lastPlace = useRef(initialPlace);
  const [requestedPlace, setRequestedPlace] = useState<{ name: string }>();
  const [notice, setNotice] = useState('');
  useEffect(() => {
    const request = new AbortController();
    void suggest(word, sense.meaning.slice(0, 300), sense.pos.slice(0, 48), request.signal)
      .then(result => {
        if (request.signal.aborted) return;
        setSuggestions(result);
        if (ambiguous) setSearch((result.synonyms[0] || result.related[0] || word).slice(0, 200));
      })
      .catch(() => {
        if (request.signal.aborted) return;
        setNotice('Подсказки недоступны. Можно ввести свою.');
        if (ambiguous) setSearch(word);
      });
    return () => request.abort();
  }, [word, sense.meaning, sense.pos, ambiguous]);

  function change(next: Scene) {
    setPast(previous => [...previous.slice(-9), scene]);
    setFuture([]);
    setScene(next);
  }
  function choose(kind: Kind, image: HTMLCanvasElement, item: Item | undefined, automatic: boolean) {
    // Independent media requests may finish in either order. Always merge
    // into the latest scene instead of the scene that launched the request.
    const append = kind === 'object' && adding && !automatic;
    const isolated = kind === 'object' && item && Math.min(image.width, image.height) >= 200
      ? isolateSubject(image) : undefined;
    if (!automatic) {
      setPast(previous => [...previous.slice(-9), scene]);
      setActive(kind);
      if (kind === 'object') setAdding(false);
    }
    setScene(previous => {
      const current = !automatic && !visible(previous, kind) ? { ...previous, mode: 'both' as const } : previous;
      let next = replaceLayer(current, kind, image, item, append && current.objects.length < 3);
      if (isolated) next = updateLayer(next, kind, { ...next.objects[next.index], image: isolated });
      return automatic ? { ...next, mode: previous.mode } : next;
    });
    setFuture([]);
  }
  function save() {
    const preview = canvas();
    draw(preview, scene);
    onSave({ scene, preview, hint: hint.trim(), placeQuery: lastPlace.current, ...sense });
  }
  const hasImage = (scene.objects.length && visible(scene, 'object')) || (scene.place && visible(scene, 'place'));
  return <div className="memory-body" onPaste={event => {
    if (event.target instanceof HTMLInputElement || event.target instanceof HTMLTextAreaElement) return;
    const file = Array.from(event.clipboardData.files).find(value => value.type.startsWith('image/'));
    if (file) {
      event.preventDefault();
      const target = event.target instanceof Element ? event.target.closest<HTMLElement>('.image-row') : null;
      const kind = target?.dataset.kind === 'place' ? 'place' : target ? 'object' : active;
      setPasted({ file, kind });
    }
  }}>
    <SceneEditor scene={scene} active={active} onActive={setActive} onChange={change}
      canUndo={past.length > 0} canRedo={future.length > 0}
      undo={() => {
        const previous = past.at(-1);
        if (!previous) return;
        setFuture([scene, ...future]);
        setScene(previous);
        setPast(past.slice(0, -1));
      }}
      redo={() => {
        if (!future[0]) return;
        setPast([...past, scene]);
        setScene(future[0]);
        setFuture(future.slice(1));
      }} />
    <ImageRow requestedQuery={requestedObject} withExamples={withExamples} kind="object" initial={search} layer={selectedLayer(scene, 'object')} onFocus={() => setActive('object')}
      addLayer={scene.objects.length > 0 && scene.objects.length < 3 ? () => setAdding(!adding) : undefined}
      adding={adding} onManualLoad={setLoadingObject} onChoose={(image, item, automatic) => choose('object', image, item, automatic)}
      pasted={pasted?.kind === 'object' ? pasted.file : undefined} />
    <ImageRow kind="place" withExamples={withExamples} initial={initialPlace} layer={scene.place} onFocus={() => setActive('place')}
      requestedQuery={requestedPlace} onManualLoad={setLoadingPlace} onQuery={term => { lastPlace.current = term; }}
      onChoose={(image, item, automatic) => choose('place', image, item, automatic)} pasted={pasted?.kind === 'place' ? pasted.file : undefined} />
    <Location places={places} onChoose={setRequestedPlace} />
    <details className="memory-hints">
      <summary>Подсказка к слову</summary>
      {notice && <p role="status">{notice}</p>}
      {suggestions && ([
        ['Синонимы', suggestions.synonyms],
        ['Связанные слова', suggestions.related],
        ['Созвучия', suggestions.sounds],
        ['Действия', suggestions.actions],
      ] as const).map(([label, items]) => items.length > 0 && <div key={label}>
        <span>{label}</span>
        {items.slice(0, 6).map(item => <button key={item} onClick={() => {
          setHint(item);
          setRequestedObject({ name: item.slice(0, 200) });
        }}>{item}</button>)}
      </div>)}
      <label>Своя подсказка<input value={hint} maxLength={160} onChange={event => setHint(event.target.value)} /></label>
    </details>
    <div className="memory-footer">
      <p>Фото остаются в этой вкладке. Для поиска отправляется только запрос.</p>
      <Button disabled={loadingObject || loadingPlace || (!hasImage && scene.mode !== 'text')} onClick={save}>Запомнить</Button>
    </div>
  </div>;
}

export function MemoryDialog({ result, lesson, places, saved, onSave, onReset, onClose }: Props) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [card, setCard] = useState(saved);
  const [step, setStep] = useState<Step>('edit');
  const [revision, setRevision] = useState(0);
  const word = result.lexical?.headword || result.original;
  const senses = result.lexical?.entries.flatMap(entry => entry.senses.map(sense => ({
    meaning: sense.translation, pos: entry.pos,
  }))).filter(item => item.meaning) ?? [];
  if (!senses.length) {
    for (const meaning of result.translation.split(';').map(value => value.trim()).filter(Boolean)) {
      senses.push({ meaning, pos: '' });
    }
  }
  const [index, setIndex] = useState(Math.max(0, senses.findIndex(sense => sense.meaning === saved?.meaning && sense.pos === saved.pos)));
  const sense = senses[index];
  useLayoutEffect(() => {
    const node = dialog.current!;
    node.showModal();
    node.querySelector<HTMLElement>('#memory-title')?.focus({ preventScroll: true });
    return () => node.close();
  }, []);
  useLayoutEffect(() => {
    dialog.current?.scrollTo(0, 0);
  }, [step, revision, index]);
  return <dialog ref={dialog} className="memory" aria-labelledby="memory-title"
    onCancel={event => { event.preventDefault(); onClose(); }} onKeyDown={event => event.stopPropagation()}>
    <div className="memory-header">
      <h2 id="memory-title" tabIndex={-1}>{step === 'edit' ? lesson ? 'Учебный пример' : 'Создать ассоциацию' : 'Вспомнить'}</h2>
      <Button variant="ghost" size="sm" onClick={() => {
        setCard(undefined);
        places.clear();
        setRevision(value => value + 1);
        setStep('edit');
        onReset();
      }}>Сбросить</Button>
      <Button size="icon" variant="ghost" aria-label="Закрыть ассоциацию" onClick={onClose}><X aria-hidden="true" /></Button>
    </div>
    {step === 'edit' ? <>
      <div className="sense"><strong lang="en">{word}</strong>
        {senses.length > 1 ? <select aria-label="Значение" value={index} onChange={event => setIndex(+event.target.value)}>
          {senses.map((option, i) => <option key={i} value={i}>{option.meaning}{option.pos && ' · ' + option.pos}</option>)}
        </select> : <span>{sense.meaning}</span>}
      </div>
      <Editor key={`${revision}:${index}`} places={places} word={word} sense={sense} ambiguous={index > 0 || (!result.lexical && senses.length > 1 && !['pillow', 'goose'].includes(word.toLowerCase()))}
        saved={card?.meaning === sense.meaning && card.pos === sense.pos ? card : undefined}
        onSave={next => { setCard(next); onSave(next); setStep('question'); }} />
    </> : card && <Practice word={word} step={step} onStep={setStep} card={card} />}
  </dialog>;
}
