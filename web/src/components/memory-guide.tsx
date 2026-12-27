import { ChevronRight, PlayCircle } from 'lucide-react';
import { examples } from '@/lib/memory-examples';
import { Button } from './ui/button';

const exercises = [
  [51, '00:51', 'Свяжите слово с его значением.'],
  [82, '01:22', 'Найдите знакомое созвучие.'],
  [94, '01:34', 'Придумайте действие.'],
  [128, '02:08', 'Поставьте предмет в знакомую комнату.'],
  [140, '02:20', 'Вспомните, где встретили слово.'],
  [246, '04:06', 'Добавьте личное фото.'],
] as const;
const video = 'https://www.youtube.com/watch?v=6BM72ALRUbA';

export function MemoryGuide({ onPractice }: { onPractice: () => void }) {
  const bed = examples.find(item => item.id === 'example-bedroom')!;
  const pillow = examples.find(item => item.id === 'example-pillow')!;
  return <section id="remember" className="memory-guide" aria-labelledby="guide-title">
    <article className="guide-scene">
      <div>
        <p className="guide-kicker">Попробуйте в браузере</p>
        <h2 id="guide-title">Как запомнить слово</h2>
        <p>Произнесите <em lang="en">pillow</em>. Слышите «пила»? Представьте, как она разрезает подушку на вашей кровати. Повсюду летят перья.</p>
        <p>Подберите образ, выберите знакомое место и подвигайте предмет. Потом переверните карточку, чтобы проверить себя.</p>
        <Button className="practice-link" onClick={onPractice}>Попробовать с pillow <ChevronRight size={17} aria-hidden="true" /></Button>
        <p className="guide-note">Без установки и подключения к Anki. Ваши фотографии остаются во вкладке.</p>
      </div>
      <figure>
        <div className="guide-photo">
          <img src={bed.url} className="guide-bg" loading="lazy" alt="" />
          <img src={pillow.url} className="guide-object" loading="lazy" alt="Подушка над кроватью в спальне" />
          <span lang="en">pillow</span>
        </div>
        <figcaption>Фото для примера · <a href={pillow.source} rel="noreferrer">PenCooper93</a>, <a href="https://creativecommons.org/licenses/by-sa/3.0/" rel="noreferrer">CC BY-SA 3.0</a> (вырезка) · <a href={bed.source} rel="noreferrer">GregoryButler</a>, CC0</figcaption>
      </figure>
    </article>
    <div className="guide-learn">
      <div>
        <h3>Сначала вспомните сами</h3>
        <p>Когда увидите <em lang="en">pillow</em> снова, попробуйте восстановить сцену до того, как откроете ответ. Если застряли, возьмите подсказку. В демо можно повторить попытку сразу.</p>
      </div>
      <div>
        <h3>Когда повторять в Anki</h3>
        <p>В Anki вы оцениваете, как легко дался ответ. Трудные слова вернутся раньше, знакомые — позже. Так вы возвращаетесь к нужным карточкам без ручного расписания.</p>
        <a href="https://docs.ankiweb.net/manual/studying" rel="noreferrer">Как повторять в Anki ↗</a>
      </div>
    </div>
    <details className="guide-clip">
      <summary>Упражнения по ролику о мнемотехнике</summary>
      <ol>{exercises.map(([seconds, time, exercise]) => <li key={seconds}>
        <a href={video + '&t=' + seconds + 's'} rel="noreferrer" aria-label={'Ролик, ' + time + '. ' + exercise}>
          <PlayCircle size={16} aria-hidden="true" /><time>{time}</time><span>{exercise}</span>
        </a>
      </li>)}</ol>
    </details>
  </section>;
}
