from __future__ import annotations

DEFAULT_MODEL_NAME = "Translator"
MEMORY_MODEL_NAME = "Translator Memory"
DEFAULT_MODEL_FIELDS = [
    "word",
    "translation",
    "example_en",
    "definitions_en",
    "image",
]

MEMORY_MODEL_FIELDS = [*DEFAULT_MODEL_FIELDS, "hint", "reverse"]
MEMORY_FRONT = """
<div class="mc-card mc-front">
  <div class="mc-word">{{word}}</div>
  {{#hint}}{{hint:hint}}{{/hint}}
</div>
""".strip()
MEMORY_BACK = """
<div class="mc-card mc-back">
  <div class="mc-word">{{word}}</div>
  <div class="mc-translation">{{translation}}</div>
  {{#image}}<div class="mc-image">{{image}}</div>{{/image}}
  {{#hint}}<div class="mc-block">{{hint}}</div>{{/hint}}
  {{#definitions_en}}<div class="mc-block">{{definitions_en}}</div>{{/definitions_en}}
  {{#example_en}}<div class="mc-block">{{example_en}}</div>{{/example_en}}
</div>
""".strip()
MEMORY_REVERSE_FRONT = """
{{#reverse}}
<div class="mc-card mc-front">
  <div class="mc-translation">{{translation}}</div>
  {{#image}}<div class="mc-image">{{image}}</div>{{/image}}
  {{#hint}}{{hint:hint}}{{/hint}}
</div>
{{/reverse}}
""".strip()
MEMORY_REVERSE_BACK = MEMORY_BACK

DEFAULT_FRONT_TEMPLATE = """
<div class="mc-card mc-front">
  {{#image}}
    <div class="mc-image-wrap">
      <div class="mc-image">{{image}}</div>
    </div>
  {{/image}}
  <div class="mc-topline">Translator</div>
  <div class="mc-word">{{word}}</div>

  {{#example_en}}
    <div class="mc-block">
      <div class="mc-label">Examples</div>
      <div class="mc-examples">{{example_en}}</div>
    </div>
  {{/example_en}}
</div>
""".strip()

DEFAULT_BACK_TEMPLATE = """
<div class="mc-card mc-back">
  {{#image}}
    <div class="mc-image-wrap">
      <div class="mc-image">{{image}}</div>
    </div>
  {{/image}}
  <div class="mc-topline">Translator</div>
  <div class="mc-word">{{word}}</div>

  <div class="mc-block">
    <div class="mc-label">Translation</div>
    <div class="mc-translation">{{translation}}</div>
  </div>

  {{#definitions_en}}
    <div class="mc-block">
      <div class="mc-label">Definitions</div>
      <div class="mc-definitions">{{definitions_en}}</div>
    </div>
  {{/definitions_en}}

  {{#example_en}}
    <div class="mc-block">
      <div class="mc-label">Examples</div>
      <div class="mc-examples">{{example_en}}</div>
    </div>
  {{/example_en}}
</div>
""".strip()

DEFAULT_MODEL_CSS = """
.nightMode.card,
.nightMode .card,
.card {
  --bg: #000000;
  --surface: #0b0b0b;
  --line: #232323;
  --text: #ececec;
  --muted: #a7a7a7;
  --accent: #cfcfcf;
  --highlight: transparent;
  margin: 0;
  padding: 18px 14px;
  font-family: "SF Pro Text", "Segoe UI", "Noto Sans", sans-serif;
  font-size: 21px;
  line-height: 1.45;
  color: var(--text);
  background: #000;
}

.mc-card {
  border: 1px solid var(--line);
  border-radius: 16px;
  background: var(--surface);
  padding: 16px;
  text-align: left;
  box-shadow: 0 8px 26px rgba(0, 0, 0, 0.45);
}

.mc-image-wrap {
  margin: -16px -16px 12px;
  border-bottom: 1px solid var(--line);
  overflow: hidden;
  border-top-left-radius: 16px;
  border-top-right-radius: 16px;
}

.mc-image {
  width: 100%;
  display: flex;
  justify-content: center;
  align-items: center;
  background: #030303;
}

.mc-image img {
  display: block;
  width: 100%;
  height: auto;
  max-height: 360px;
  object-fit: contain;
}

.mc-topline {
  font-size: 11px;
  letter-spacing: 0.14em;
  text-transform: uppercase;
  color: var(--muted);
  font-weight: 700;
}

.mc-word {
  margin-top: 6px;
  margin-bottom: 10px;
  font-size: 36px;
  line-height: 1.15;
  font-weight: 800;
  color: #ffffff;
  text-wrap: balance;
}

.mc-block {
  margin-top: 12px;
  border: 1px solid var(--line);
  border-radius: 12px;
  padding: 10px 12px;
  background: #050505;
}

.mc-label {
  margin-bottom: 6px;
  font-size: 11px;
  letter-spacing: 0.08em;
  text-transform: uppercase;
  color: var(--muted);
  font-weight: 700;
}

.mc-translation {
  font-size: 26px;
  line-height: 1.25;
  font-weight: 650;
  color: #f1f1f1;
}

.mc-examples {
  font-size: 18px;
  line-height: 1.45;
  text-align: left;
  white-space: normal;
}

.mc-definitions {
  font-size: 17px;
  line-height: 1.45;
  color: #d8d8d8;
}

.mc-definitions i {
  color: #d8d8d8;
}

.hl,
mark {
  background: transparent;
  color: inherit;
  font-weight: 800;
  border-radius: 0;
  padding: 0;
}

.mc-translation br,
.mc-examples br,
.mc-definitions br {
  content: "";
  display: block;
  margin-top: 0.22em;
}
""".strip()

# Titles and source URLs often contain the answer. Keep them available on
# both answer sides while hiding them from visual and assistive recall cues.
MEMORY_MODEL_CSS = (
    DEFAULT_MODEL_CSS
    + """

.mc-front .mc-credit { display: none; }
.mc-back .mc-credit { color: var(--muted); padding: 10px 12px; }
.mc-back .mc-credit a { color: #b7cde9; text-decoration: none; }
.mc-back .mc-credit a:hover { text-decoration: underline; }
.mc-card .mc-image { margin: 12px 0; border-radius: 10px; overflow: hidden; }
.mc-front a.hint {
  display: inline-block;
  margin-top: 6px;
  padding: 8px 15px;
  border-radius: 20px;
  background: #19293a;
  color: #93c9ff;
  text-decoration: none;
  font-size: 17px;
  font-weight: 550;
  text-transform: capitalize;
}
.mc-front div.hint { color: #d3dae2; margin-top: 12px; }
.mc-card a:focus-visible { outline: 2px solid #93c9ff; outline-offset: 3px; }
"""
)
