[![Translator — перевод под курсором, из английского в русский](docs/assets/translator-banner.png)](https://github.com/gorodtx/selection-translator/releases/download/macos-v0.3.1-rc.5/Translator-0.3.1-macos-arm64.dmg)

<p align="center">
  <a href="https://github.com/gorodtx/selection-translator/releases/download/macos-v0.3.1-rc.5/Translator-0.3.1-macos-arm64.dmg"><strong>🍎 Скачать для Mac</strong></a> ·
  <a href="docs/development.md"><strong>🐧 GNOME / Arch Linux</strong></a> ·
  <a href="docs/windows_bootstrap.md"><strong>Windows bootstrap</strong></a> ·
  <a href="https://github.com/gorodtx/selection-translator/issues">💬 Обратная связь</a>
</p>

<p align="center">Apple Silicon · macOS 26+ · <a href="https://github.com/gorodtx/selection-translator/releases/tag/macos-v0.3.1-rc.5">0.3.1 RC5 (458)</a> · DMG 42,34 МБ</p>

<p align="center">
  <a href="https://developer.apple.com/documentation/swiftui"><img src="site/assets/badges/swiftui.svg" alt="SwiftUI"></a>
  <a href="https://developer.apple.com/documentation/appkit"><img src="site/assets/badges/appkit.svg" alt="AppKit"></a>
  <a href="https://developer.apple.com/documentation/translation"><img src="site/assets/badges/translation.svg" alt="Apple Translation"></a>
  <a href="https://www.gtk.org/"><img src="site/assets/badges/gtk.svg" alt="GTK4"></a>
  <a href="https://www.python.org/"><img src="site/assets/badges/python.svg" alt="Python"></a>
  <a href="https://docs.aiohttp.org/"><img src="site/assets/badges/aiohttp.svg" alt="aiohttp"></a>
  <a href="https://spacy.io/"><img src="site/assets/badges/spacy.svg" alt="spaCy"></a>
  <a href="https://sqlite.org/fts5.html"><img src="site/assets/badges/sqlite.svg" alt="SQLite / FTS5"></a>
  <a href="https://github.com/amikey/anki-connect"><img src="site/assets/badges/anki.svg" alt="AnkiConnect"></a>
</p>

<h2 align="center">Как это работает</h2>

<p>
  <b>Где угодно.</b> Любой копируемый текст: выделение читается через Accessibility, иначе через ⌘C.<br>
  <b>Мгновенно.</b> ⌥⌘T — и под курсором перевод словаря и переводчика Apple прямо на Mac.<br>
  <b>Бесплатно.</b> Следом Google Translate и Cambridge — без ключей и подписок, своя LLM не нужна.<br>
  <b>Офлайн.</b> Без сети работают Apple и скачанные базы; онлайн-источники выключаются.<br>
  <b>Anki — по желанию.</b> Без него есть перевод, примеры и история; Anki — только для карточек.
</p>

<picture><img src="docs/assets/translator-film.avif" width="100%" alt="Ролик о Translator: выделенное слово переводится прямо под курсором"></picture>

<p align="center">
  <a href="docs/anki-memory.md">Как связать слово с образом и местом встречи</a> ·
  <a href="https://translator.94.156.237.179.nip.io/site/#remember">Попробовать в браузере</a> ·
  <a href="docs/memory/TRY.md">Руководство</a> ·
  <a href="docs/memory/EPIC-06-TRANSLATOR-MEMORY.md">Эпик 06</a>
</p>

<h2 align="center">Офлайн-базы</h2>

<div align="center">

| База | Содержимое |
| --- | --- |
| [`primary.sqlite3`](https://github.com/gorodtx/selection_translator_anki/releases/download/db-a6f07d1e1c28/primary.sqlite3) | Основные англо-русские примеры и лексикон |
| [`fallback.sqlite3`](https://github.com/gorodtx/selection_translator_anki/releases/download/db-a6f07d1e1c28/fallback.sqlite3) | Дополнительные англо-русские примеры |
| [`definitions_pack.sqlite3`](https://github.com/gorodtx/selection_translator_anki/releases/download/db-a6f07d1e1c28/definitions_pack.sqlite3) | Английские определения |

</div>

Базы скачиваются из настроек приложения и хранятся локально; с каждым обновлением приложения повторная загрузка не нужна. [Готовый комплект и SHA256](https://github.com/gorodtx/selection_translator_anki/releases/tag/db-a6f07d1e1c28).

---

<p align="center">© 2026 Translator contributors · <a href="LICENSE">Лицензия MIT</a></p>
