"""Probe the local HTTP adapter and render its payload in an isolated Anki collection.

Run from the repository root with uv run --no-sync python -m scripts.check_memory_anki.
The user's running instance, add-ons, configuration and media are never opened.
"""

from __future__ import annotations

import argparse
import asyncio
import html
from importlib import import_module, metadata
import json
import os
from pathlib import Path
import sys
import tempfile

from PIL import Image

from desktop_app.application.use_cases.anki_flow import AnkiFlow, AnkiOutcome
from desktop_app.application.use_cases.anki_upsert import (
    AnkiFieldAction,
    AnkiImageAction,
    AnkiUpsertDecision,
)
from desktop_app.config import AnkiConfig, AnkiFieldMap
from desktop_app.infrastructure.anki.service import AnkiService
from desktop_app.infrastructure.anki.templates import MEMORY_MODEL_NAME
from desktop_app.infrastructure.services.runtime import AsyncRuntime
from tests.fakes.anki_connect import FakeAnkiConnect, FakeAnkiState
from translate_logic.models import FieldValue, TranslationResult

_PACKAGES = Path("/Applications/Anki.app/Contents/Resources/app_packages")
_SAMPLE_CREDIT = "Domestic Goose <test> & source"


def transfer(image: Path, *, reverse: bool, credit: str) -> FakeAnkiState:
    config = AnkiConfig(
        deck="English",
        model=MEMORY_MODEL_NAME,
        fields=AnkiFieldMap(
            word="word",
            translation="translation",
            example_en="example_en",
            definitions_en="definitions_en",
            image="image",
        ),
    )
    state = FakeAnkiState()
    runtime = AsyncRuntime()
    with FakeAnkiConnect(state) as server:
        runtime.start()
        service = AnkiService(runtime, timeout_seconds=5, base_url=server.url)
        try:
            flow = AnkiFlow(service=service)
            assert flow.create_memory_model().result(10).success
            text = TranslationResult(translation_ru=FieldValue.present("гусь"))
            preview = flow.prepare_upsert(config, "goose", text).result(10).preview
            assert preview and not preview.matches
            decision = AnkiUpsertDecision(
                create_new=True,
                target_note_ids=(),
                translation_action=AnkiFieldAction.REPLACE_WITH_SELECTED,
                definitions_action=AnkiFieldAction.KEEP_EXISTING,
                examples_action=AnkiFieldAction.KEEP_EXISTING,
                image_action=AnkiImageAction.REPLACE_WITH_SELECTED,
                selected_translations=("гусь",),
                selected_examples_en=(),
                selected_definitions_en=(),
                image_path=str(image),
                memory_hint="Вспомни столик у окна",
                memory_reverse=reverse,
                image_credit=credit,
            )
            result = flow.apply_upsert(
                config=config, original_text="goose", preview=preview, decision=decision
            ).result(10)
            assert result.outcome == AnkiOutcome.SUCCESS, result.message
            assert len(state.notes) == len(state.media) == 1
            assert next(iter(state.media.values())) == image.read_bytes()
        finally:
            asyncio.run_coroutine_threadsafe(service.close(), runtime.loop).result(5)
            runtime.stop()
    return state


def render(
    root: Path,
    state: FakeAnkiState,
    *,
    reverse: bool,
    credit: str,
    capture: Path | None = None,
) -> dict[str, object]:
    # Anki's Python modules ship only as version-specific bytecode in the Mac app.
    # This optional probe intentionally does not import the desktop UI (aqt).
    collection_type = import_module("anki.collection").Collection
    root.mkdir()
    db = str(root / "test.anki2")
    col = collection_type(db)
    filename, data = next(iter(state.media.items()))
    try:
        assert col.note_count() == 0
        creation = next(data for action, data in state.calls if action == "createModel")
        assert creation["modelName"] == MEMORY_MODEL_NAME
        model = col.models.new(creation["modelName"])
        fields = creation["inOrderFields"]
        assert isinstance(fields, list)
        for field in fields:
            assert isinstance(field, str)
            col.models.add_field(model, col.models.new_field(field))
        templates = creation["cardTemplates"]
        assert isinstance(templates, list) and len(templates) == 2
        for spec in templates:
            assert isinstance(spec, dict)
            tmpl = col.models.new_template(spec["Name"])
            tmpl["qfmt"], tmpl["afmt"] = spec["Front"], spec["Back"]
            col.models.add_template(model, tmpl)
        model["css"] = creation["css"]
        col.models.add(model)
        note = col.new_note(model)
        for field, value in next(iter(state.notes.values())).fields.items():
            note[field] = value
        assert col.media.write_data(filename, data) == filename
        col.add_note(note, col.decks.id("English"))
        cards = {card.ord: card.id for card in note.cards()}
        assert set(cards) == ({0, 1} if reverse else {0})
    finally:
        col.close()
    col = collection_type(db)
    try:
        card = col.get_card(cards[0])
        front, back = card.question(), card.answer()
        assert "goose" in front and "гусь" not in front and filename not in front
        assert "гусь" in back and filename in back and "столик" in back
        parts = [
            html.escape(part)
            for line in credit.splitlines()
            for part in line.split(" · ")
        ]
        assert all(part in back for part in parts)
        assert "goose" not in filename.lower()
        if reverse:
            other = col.get_card(cards[1])
            assert "гусь" in other.question() and filename in other.question()
            assert 'class="mc-word">goose' not in other.question()
            assert 'class="mc-word">goose' in other.answer()
            assert 'alt="Сцена для повторения"' in other.question()
            assert all(part in other.answer() for part in parts)
            if capture:
                # The files are limited to this probe's generated templates,
                # its test JPEG/PNG and its four rendered card faces.
                capture.mkdir(mode=0o700, parents=True, exist_ok=False)
                (capture / filename).write_bytes(data)
                for name, body in (
                    ("question", front),
                    ("answer", back),
                    ("reverse", other.question()),
                    ("reverse-answer", other.answer()),
                ):
                    (capture / f"{name}.html").write_text(
                        '<!doctype html><meta charset="utf-8">'
                        '<meta name="viewport" content="width=device-width, initial-scale=1">'
                        '<body class="card">' + body + "</body>",
                        encoding="utf-8",
                    )
        assert (Path(col.media.dir()) / filename).read_bytes() == data
        assert col.note_count() == 1
        return dict(
            anki=metadata.version("anki"),
            collection="reopened",
            transport="loopback stand-in",
            media_bytes=len(data),
            separate_question_answer=True,
            notes=col.note_count(),
            cards=len(cards),
        )
    finally:
        col.close()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--scene", type=Path, help="Use a test export instead of a generated image"
    )
    parser.add_argument("--credits", type=Path, help="Credits of the test scene")
    parser.add_argument(
        "--capture", type=Path, help="New folder for rendered card faces"
    )
    args = parser.parse_args()
    credit = (
        args.credits.read_text(encoding="utf-8") if args.credits else _SAMPLE_CREDIT
    )
    capture = args.capture.resolve() if args.capture else None
    if _PACKAGES.is_dir():
        sys.path.append(str(_PACKAGES))
    with tempfile.TemporaryDirectory(prefix="translator-anki-probe-") as directory:
        root = Path(directory).resolve()
        image = root / "scene.png"
        if args.scene:
            image = root / ("scene" + args.scene.suffix)
            image.write_bytes(args.scene.read_bytes())
        else:
            Image.new("RGB", (640, 480), (35, 90, 160)).save(image)
        os.environ["HOME"] = str(root)
        previous = Path.cwd()
        try:
            os.chdir(root)
            forward = transfer(image, reverse=False, credit=credit)
            both = transfer(image, reverse=True, credit=credit)
            image.unlink()
            print(
                json.dumps(
                    {
                        "forward": render(
                            root / "forward", forward, reverse=False, credit=credit
                        ),
                        "with_reverse": render(
                            root / "both",
                            both,
                            reverse=True,
                            credit=credit,
                            capture=capture,
                        ),
                    }
                )
            )
        finally:
            os.chdir(previous)


if __name__ == "__main__":
    main()
