import { Accordion, AccordionContent, AccordionItem, AccordionTrigger } from '@/components/ui/accordion';
import { repository } from '@/lib/platform';

const items = [
  ['Как попробовать перевод?', 'Нажмите «Перевести», чтобы перевести всю фразу. Для перевода отдельного слова сначала выделите его мышью. На телефоне касание дуги выбирает всю фразу. Заменить пример можно через «Свой текст».'],
  ['Это настоящий перевод?', 'Да. Страница обращается к тому же Python-движку, что и приложение. Результат приходит с сервера; готового списка ответов здесь нет. Сервер использует сетевые источники и подключённые словарные базы. Если сетевой перевод недоступен, компактная модель OPUS-MT переводит на сервере; этот источник подписан в окне. Apple Dictionary и Apple Translation работают в установленной версии для Mac.'],
  ['Где работает приложение?', 'Версия для Mac рассчитана на Apple Silicon и macOS 26 или новее. Также есть версия для GNOME / Arch Linux. Онлайн-демо можно открыть в браузере; установка для этого не нужна.'],
  ['Нужен ли Anki?', 'Нет. В установленном приложении AnkiConnect позволяет добавлять карточки в вашу коллекцию. Редактор ассоциаций можно попробовать здесь, в браузере. Карточка остаётся в этой вкладке.'],
  ['Что происходит с введённым текстом?', 'По кнопке «Перевести» на сервер отправляется выделенный фрагмент или вся фраза, если ничего не выделено. Текст может передаваться Google или Cambridge. История демо хранится только в памяти этой вкладки и исчезает после перезагрузки. Резервная модель OPUS-MT работает на нашем сервере. Для пробы используйте текст без личной информации.'],
];
export default function FAQs() {
  return <section id="faq" className="faq-section" aria-labelledby="faq-title">
    <div className="faq-heading"><h2 id="faq-title">Есть вопрос?</h2><p>Несколько ответов перед установкой.</p><a href={`${repository}/issues`}>Написать нам ↗</a></div>
    <Accordion type="single" collapsible className="faq-list">
      {items.map(([question, answer]) => <AccordionItem key={question} value={question ?? ''}><AccordionTrigger>{question}</AccordionTrigger><AccordionContent><p>{answer}</p></AccordionContent></AccordionItem>)}
    </Accordion>
  </section>;
}
