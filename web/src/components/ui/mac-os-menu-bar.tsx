import { BookOpen, Download, Heart, HelpCircle, History } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { repository } from '@/lib/platform';

interface MacOSMenuBarProps { onHistory: (trigger: HTMLButtonElement) => void; download: string; embedded: boolean; }
export default function MacOSMenuBar({ onHistory, download, embedded }: MacOSMenuBarProps) {
  return <header className="menu-bar">
    <nav aria-label="Главное меню" className="menu-inner">
      {embedded ? <span className="demo-label">Веб-демо</span> :
        <a className="brand" href="./" aria-label="Translator — начало страницы"><img src="./assets/icon.png" alt="" width="26" height="26" /><span>Translator</span></a>}
      <div className="menu-links">
        <a href={repository} target="_blank" rel="noreferrer">GitHub <span aria-hidden="true">↗</span></a>
        <Button variant="ghost" size="sm" onClick={event => onHistory(event.currentTarget)} aria-label="История переводов"><History aria-hidden="true" data-icon="inline-start" /><span className="menu-label">История</span></Button>
        <a href="#remember" aria-label="Как запомнить слово"><BookOpen aria-hidden="true" /><span className="menu-label">Запомнить слово</span></a>
        <a href="#faq" aria-label="Частые вопросы"><HelpCircle aria-hidden="true" /><span className="menu-label">FAQ</span></a>
        {!embedded && <>
          <Button variant="ghost" size="sm" disabled title="Ссылка поддержки появится позже" aria-label="Поддержать — скоро"><Heart aria-hidden="true" data-icon="inline-start" /></Button>
          <a href={download} className="menu-download" aria-label="Скачать приложение"><Download aria-hidden="true" /></a>
        </>}
      </div>
    </nav>
  </header>;
}
