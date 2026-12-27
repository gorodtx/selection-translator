import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { ArrowDown, ArrowLeft, Check, Pencil, X } from 'lucide-react';
import Cloudscape from '@/components/ui/cloudscape';
import { SpinningText } from '@/components/ui/spinning-text';
import MacOSMenuBar from '@/components/ui/mac-os-menu-bar';
import FAQs from '@/components/ui/faqs-component';
import { Button } from '@/components/ui/button';
import { LiquidGlassCard } from '@/components/ui/liquid-weather-glass';
import { TranslationPopup } from '@/components/translation-popup';
import { translate, type Translation } from '@/lib/api';
import { detectPlatform, linuxDownload, macDownload, repository } from '@/lib/platform';
import { MemoryDialog } from '@/components/memory-dialog';
import { MemoryGuide } from '@/components/memory-guide';
import type { Card } from '@/lib/scene';
import { LocalPlaces } from '@/lib/places';

// The exercise has its own word and definition, not an API translation
// or an entry in the user's translation history.
const lesson = { original: 'pillow', translation: 'подушка', lexical: null };
const initialText = 'I read a book on the train every morning on my way to work.';
interface HistoryEntry { id: number; query: string; result: Translation; card?: Card }

export default function App({ landing }: { landing: boolean }) {
  const [text, setText] = useState(initialText);
  const [selected, setSelected] = useState('');
  const [editing, setEditing] = useState(false);
  const [query, setQuery] = useState('');
  const [result, setResult] = useState<Translation | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState('');
  const [history, setHistory] = useState<HistoryEntry[]>([]);
  const [historyOpen, setHistoryOpen] = useState(false);
  const [entryId, setEntryId] = useState<number>();
  const [memoryOpen, setMemoryOpen] = useState(false);
  const [lessonOpen, setLessonOpen] = useState(false);
  const [lessonCard, setLessonCard] = useState<Card>();
  const [places] = useState(() => new LocalPlaces());
  const current = history.find(entry => entry.id === entryId);
  const Content = landing ? 'section' : 'main';
  const Heading = landing ? 'h2' : 'h1';
  const [dark, setDark] = useState(matchMedia('(prefers-color-scheme: dark)').matches);
  const sceneRef = useRef<HTMLDivElement>(null);
  const abortRef = useRef<AbortController | null>(null);
  const generation = useRef(0);
  const translateRef = useRef<HTMLButtonElement>(null);
  const historyTrigger = useRef<HTMLButtonElement | null>(null);
  const targetText = selected || text.trim();
  const platform = detectPlatform(navigator.userAgent, navigator.platform, navigator.maxTouchPoints);
  const download = platform === 'linux' ? linuxDownload : macDownload;

  useLayoutEffect(() => {
    // On a direct link the browser can look for the fragment before React
    // mounts the exercise. Leave restored scroll positions alone.
    const id = window.location.hash.slice(1);
    if (!window.scrollY && (id === 'remember' || (landing && id === 'interactive'))) {
      document.getElementById(id)?.scrollIntoView({ block: 'start' });
    }
  }, [landing]);

  const closePopup = () => {
    setMemoryOpen(false);
    generation.current++; abortRef.current?.abort(); setQuery(''); setLoading(false); setResult(null); setError('');
    requestAnimationFrame(() => translateRef.current?.focus({ preventScroll: true }));
  };
  const closeHistory = () => {
    setHistoryOpen(false);
    if (!query) historyTrigger.current?.focus({ preventScroll: true });
  };
  useEffect(() => {
    const onSelection = () => {
      const selection = window.getSelection();
      const node = sceneRef.current?.querySelector('.curved-text');
      if (node && selection?.anchorNode && selection.focusNode && node.contains(selection.anchorNode) && node.contains(selection.focusNode) && selection.toString().trim()) setSelected(selection.toString().trim());
    };
    const theme = matchMedia('(prefers-color-scheme: dark)');
    const onTheme = () => setDark(theme.matches);
    document.addEventListener('selectionchange', onSelection); theme.addEventListener('change', onTheme);
    return () => { document.removeEventListener('selectionchange', onSelection); theme.removeEventListener('change', onTheme); abortRef.current?.abort(); };
  }, []);
  useEffect(() => { setSelected(''); window.getSelection()?.removeAllRanges(); generation.current++; abortRef.current?.abort(); setQuery(''); setLoading(false); setMemoryOpen(false); }, [text]);

  const lookup = async (value: string) => {
    if (!value.trim()) return;
    abortRef.current?.abort(); const controller = new AbortController(); abortRef.current = controller;
    const deadline = setTimeout(() => controller.abort('deadline'), 12_000);
    const id = ++generation.current; setQuery(value); setLoading(true); setResult(null); setError(''); setMemoryOpen(false);
    try {
      const translated = await translate(value, controller.signal);
      if (id !== generation.current) return;
      setResult(translated);
      setEntryId(id);
      setHistory(entries => [{ id, query: value, result: translated }, ...entries].slice(0, 12));
    } catch (caught) {
      if (id === generation.current && controller.signal.reason === 'deadline') setError('Переводчик не ответил вовремя. Попробуйте ещё раз.');
      if (id === generation.current && !controller.signal.aborted) setError(caught instanceof Error ? caught.message : 'Перевод недоступен. Попробуйте ещё раз.');
    } finally { clearTimeout(deadline); if (id === generation.current) setLoading(false); }
  };

  function updateCard(card?: Card) {
    setHistory(entries => entries.map(entry => entry.id === entryId ? { ...entry, card } : entry));
  }
  return <>
    {!landing && <a className="skip-link" href="#main">К демо</a>}
    <Cloudscape colorBottom={dark ? '#203346' : '#87ceeb'} colorMid={dark ? '#3c4b5c' : '#f8f8f8'} colorTop={dark ? '#7f8994' : '#ffffff'}>
      <MacOSMenuBar embedded={landing} download={download} onHistory={trigger => {
        historyTrigger.current = trigger;
        setHistoryOpen(value => !value);
      }} />
      <Content id={landing ? 'interactive' : 'main'} aria-label="Демо Translator" tabIndex={-1} onKeyDown={event => {
        if (event.key !== 'Escape' || event.nativeEvent.isComposing || event.repeat) return;
        if (historyOpen) closeHistory();
        else if (query) closePopup();
      }}>
        <div ref={sceneRef} className="demo-scene" data-long={Array.from(text).length > 85} onPointerDown={event => {
          if (query && event.target instanceof Element && !event.target.closest('.popup-slot')) {
            generation.current++; abortRef.current?.abort(); setQuery(''); setLoading(false); setResult(null); setError('');
          }
        }}>
          <SpinningText onTap={() => setSelected(text.trim())}>{text}</SpinningText>
          {!query && !historyOpen && <div className="hero-center"><img src="./assets/icon.png" width="64" height="64" alt="" /><Heading>Translator</Heading><p>Английский → русский.<br />Нажмите «Перевести» или выделите часть фразы.</p></div>}
          {query && !historyOpen && <TranslationPopup key={query} query={query} result={result} loading={loading} error={error}
            onClose={closePopup} onRefresh={() => void lookup(query)} saved={Boolean(current?.card)} onMemory={() => setMemoryOpen(true)} />}
          {historyOpen && <div className="popup-slot">
            <LiquidGlassCard className="history-popup" role="region" aria-labelledby="history-title">
              <div className="popup-header"><h2 id="history-title">История</h2>
                <Button variant="ghost" size="icon" autoFocus onClick={closeHistory} aria-label="Закрыть историю"><X aria-hidden="true" /></Button>
              </div>
              <div className="history-body">
                {history.length === 0 ? <p>Здесь появятся ваши переводы.</p> : history.map(entry =>
                  <button key={entry.id} className="history-entry" onClick={() => {
                    generation.current++;
                    abortRef.current?.abort();
                    setEntryId(entry.id);
                    setQuery(entry.query);
                    setResult(entry.result);
                    setLoading(false);
                    setError('');
                    setHistoryOpen(false);
                  }}>
                    <strong>{entry.query}</strong><span>{entry.result.translation}</span>
                    {entry.card && <span>Ассоциация · {entry.card.meaning}</span>}
                  </button>
                )}
              </div>
            </LiquidGlassCard>
          </div>}
        </div>
        <div className="demo-controls">
          <Button ref={translateRef} disabled={!targetText || loading} onPointerDown={event => { if (event.pointerType === 'mouse') event.preventDefault(); }} onClick={() => { setHistoryOpen(false); setEditing(false); void lookup(targetText); }}>Перевести <ArrowLeft aria-hidden="true" data-icon="inline-end" /></Button>
          <Button variant="outline" onClick={() => setEditing(value => !value)} aria-expanded={editing} aria-controls="text-editor">{editing ? <Check aria-hidden="true" data-icon="inline-start" /> : <Pencil aria-hidden="true" data-icon="inline-start" />}{editing ? 'Готово' : 'Свой текст'}</Button>
        </div>
        <p className="selection-hint" aria-live="polite">{selected ? `Выбрано: ${selected}` : targetText ? 'Без выделения переведём всю фразу.' : 'Введите фразу в поле «Свой текст».'}</p>
        {editing && <div id="text-editor" className="text-editor"><label htmlFor="english-text">Ваша фраза на английском</label><textarea id="english-text" value={text} maxLength={200} rows={3} onChange={event => setText(event.target.value)} autoFocus spellCheck={false} /><span>{Array.from(text).length} / 200</span></div>}
        {memoryOpen && current && <MemoryDialog key={current.id} places={places} result={current.result} saved={current.card}
          onSave={updateCard} onReset={() => updateCard()} onClose={() => setMemoryOpen(false)} />}
        {lessonOpen && <MemoryDialog places={places} result={lesson} saved={lessonCard} lesson
          onSave={setLessonCard} onReset={() => setLessonCard(undefined)} onClose={() => setLessonOpen(false)} />}
        <MemoryGuide onPractice={() => setLessonOpen(true)} />
        {!landing && <section className="download-section" aria-label="Скачать приложение">
          <Button asChild variant="outline">
            <a href={download} aria-describedby={platform === 'linux' ? 'download-platform' : 'download-platform mac-preview'}>
              <ArrowDown aria-hidden="true" data-icon="inline-start" />
              {platform === 'linux' ? 'GNOME / Arch Linux' : platform === 'mac' ? 'Скачать для Mac' : 'Версия для Mac'}
            </a>
          </Button>
          <p id="download-platform">{platform === 'linux' ? 'GNOME · Arch Linux' : 'Apple Silicon · macOS 26+ · RC5'}</p>
          {platform !== 'linux' && <p id="mac-preview">macOS может заблокировать запуск.</p>}
          <div className="other-platforms">
            <a href={macDownload}>macOS</a><span aria-hidden="true">·</span><a href={linuxDownload}>GNOME / Arch Linux</a>
          </div>
        </section>}
        <FAQs />
      </Content>
      {!landing && <footer><a href={`${repository}/issues`}>Обратная связь ↗</a><a href={`${repository}/blob/main/LICENSE`}>MIT</a><span>Translator · 2026</span></footer>}
    </Cloudscape>
  </>;
}
