# Лендинг Translator

Минимальный русский сайт без сборщика/зависимостей, внешних fonts/analytics. Сейчас **LOGO_APPROVED_INTEGRATED; USER_VIDEO_INTEGRATED**: Translator Mono сохранён, пользовательская запись подключена к настоящему плееру. Generated demo/Canvas/fixture/DB endpoint в active site отсутствуют.

## Локальный preview

```bash
uv run --no-project python -m http.server 8765 --bind 127.0.0.1 --directory site
```

Открыть `http://127.0.0.1:8765/`. Это статическая presentation, не приложение и не публичный deployment. `file://` не подходит для ES modules. JavaScript проверяется `node --check site/app.js` и `node --check site/media.js`; HTML/assets/links и desktop/mobile/keyboard/media preferences проверяются отдельно в browser.

Поднимать preview только на время реальной разработки или проверки. После завершения остановить свой сервер через Ctrl+C либо по заранее подтверждённому собственному PID и проверить, что listener исчез. Фоновый preview «для просмотра» не оставлять.

## Реальное видео и логотип

Единая точка настройки — [media.js](media.js): `video` указывает на [пользовательский MP4](assets/translator-demo.mp4), `poster` — на [кадр этой записи](assets/translator-demo-poster.jpg), `captions=null` (готовых субтитров нет). `logo` указывает на [Small 64 px](assets/icon.png), рассчитанный для логического размера 32 px, `logoDark` — на [Dark Small SVG](assets/logo-dark-small.svg). `<picture>` выбирает тёмный вариант через `prefers-color-scheme`, без JavaScript theme listener. Пользователь принял artwork; после byte-match с утверждёнными exports/manifest `logoProvisional=false`. Файлы не перерисовывались. Источник и геометрия — [Mono icon system](../design/translator-icon/README.md).

Favicon [SVG](assets/favicon.svg) использует Tiny geometry; [ICO](assets/favicon.ico) содержит 16×16 и 32×32; [apple-touch PNG](assets/apple-touch-icon.png) — 180×180. Все пять файлов совпадают с `design/translator-icon/web/` по bytes/SHA256. Относительные URLs работают в root и поддиректории; internal SVG IDs изолированы `<img>`. Системная типографика, синяя/нейтральная палитра, layout и ссылки сохранены. Inter из GitHub card не подключается. Абсолютные canonical/OG image URLs не выдумываются до подтверждённого public hosting.

Видео использует нативные элементы управления, `playsinline` и `preload=metadata`. Просмотр начинается по действию пользователя. Исходный MP4 занимает 16 200 116 байт (SHA256 `2f9df652afa0668c9a4cb3eb6d7860d2407a46657206171f9c94bd9858a8cbb2`). Запись длится 43,535 с, имеет одну аудиодорожку и использует H.264, 1120×1080, 60 кадров/с. Постер взят из записи на 32,65 с. Рамка повторяет пропорцию 28:27 без обрезки. При ошибке видео появляется прямая ссылка на DMG. Если фокус был в плеере, он переходит на эту ссылку. Основное скачивание доступно над записью, второе — в подписи. Все три ссылки работают без JavaScript и ведут на один DMG.

## Статический hosting и границы

Публикуемая директория — `site/`, entry `index.html`; relative asset links поддерживают root/subpath hosting. Выбор host/DNS/deploy и Git delivery принадлежит Root. Из этого процесса ни deployment, ни публичный URL не создавались. На hosting нужны корректные MIME (`.js`, `.mp4`, `.webm`, `.vtt`), byte-range для video, HTTPS и cache policy после actual asset. Желательный CSP: default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'none'. Проверить отдельно после публикации; static preview не доказывает headers/CDN/ranges.

Для Mac доступен предварительный выпуск macos-v0.3.1-rc.4 (сборка 440, Apple Silicon, macOS 26+, DMG 28,00 МБ). При смене опубликованного пакета одновременно обновите три ссылки, текст под основной кнопкой и значения `data-release` / `data-channel` на `main`. GitHub `/releases/latest` пропускает предварительные выпуски. Для Linux сохранена ссылка GNOME / Arch. [Выпуск](https://github.com/gorodtx/selection-translator/releases/tag/macos-v0.3.1-rc.4) · [Инструкция установки](https://github.com/gorodtx/selection_translator_anki/blob/main/docs/macos.md).

## Анонимный подсчёт просмотров и скачиваний

Текущая страница не отправляет события аналитики. `data-release` и `data-channel` на `main` описывают предлагаемую версию, а `data-download="macos"` помечает три ссылки на её DMG. Эти атрибуты предназначены для будущего согласованного сборщика. Документация, Linux, видео и остальные ссылки остаются за пределами измерения.

| Событие | Когда учитывать | Какие значения передавать |
| --- | --- | --- |
| `pageview` | Один раз при открытии страницы. Обновление страницы считается новым просмотром, возврат к той же странице из кеша браузера повторно не учитывается. | `event`, `release`, `channel` |
| `download_click` | При активации любой помеченной DMG-ссылки мышью, касанием или клавиатурой. Переход по исходному `href` не зависит от доставки события. | `event`, `release`, `channel` |

Версия и канал берутся из проверенного списка опубликованных выпусков, например `macos-v0.3.1-rc.4` и `prerelease`. Адрес страницы, параметры URL, реферер и произвольные строки в события не входят. Политика страницы `no-referrer` убирает заголовок `Referer` при переходах с лендинга. Сборщик должен хранить только счётчики по календарному дню UTC, событию, выпуску и каналу. IP, User-Agent и иные сетевые метаданные могут быть видны принимающей стороне на уровне HTTP. Перед подключением нужно подтвердить настройки обработчика, прокси и журналов, при которых эти данные не сохраняются и не используются для идентификации. В схеме отсутствуют cookie, локальное хранилище, постоянные и временные идентификаторы посетителей, отпечатки браузера, данные переводов, History и Anki. События возникают только на сайте.

Отчёт показывает просмотры, переходы на DMG и отношение числа переходов к просмотрам за один период и для одного выпуска. Один человек может посмотреть страницу или нажать ссылку несколько раз. Счётчик целевого DMG в [метаданных выпуска GitHub](https://api.github.com/repos/gorodtx/selection-translator/releases/tags/macos-v0.3.1-rc.4) можно показывать отдельно с датой снимка и тегом. Он агрегирует загрузки из всех источников. Сопоставление с отдельными кликами и выводы об установках в отчёт не входят.

Открыты выбор способа сбора, хостинга и домена, срок хранения агрегатов и решение о включении. После согласования сборщика проверить в браузере состав запросов, отсутствие идентификаторов и хранилищ, отсутствие событий вне двух согласованных действий, а также прямую загрузку при отключённом JavaScript или недоступном сборщике.

Технологии представлены локальными SVG-бейджами с настоящими логотипами: SwiftUI, AppKit, Apple Translation, GTK4, Python, aiohttp, spaCy, SQLite/FTS5, AnkiConnect. [Происхождение, URLs и SHA256](assets/badges/provenance.json), [лицензии компонентов](assets/badges/README.md). Внешних загрузок badges при открытии сайта нет. Подпись страницы ссылается на MIT-лицензию проекта; лицензии корпусов и торговые марки этим не переопределяются.

История: 05.10.2026 Root опубликовал RC1; 08.10.2026 добавил preview→DMG, GNOME/Arch/feedback links при media=null. 10.10.2026 пользователь передал настоящий MP4 и попросил компактный текст, логотипы технологий и MIT footer. Ранее отменённые browser/CUA tests не возобновлялись; локальная source/HTTP проверка этой редакции фиксируется отдельно в журнале. Публичный сайт не развёрнут.

[Эпик](../docs/presentation/EPIC-03-PRESENTATION-LAYER.md) · [Журнал/evidence](../docs/presentation/PROGRESS-DELIVERY.md) · [Исследование](../docs/presentation/RESEARCH.md) · [Capture brief](../docs/presentation/VIDEO-BRIEF.md).
