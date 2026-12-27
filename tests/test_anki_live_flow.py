"""End-to-end Anki flow against a real HTTP AnkiConnect stand-in.

Anki is not installable on the build machine, so this is the only automated
proof that the add / update / merge / image path works over the wire rather
than only against hand-written fakes of our own ports.
"""

from __future__ import annotations

import asyncio
from collections.abc import Callable
from concurrent.futures import Future
import json
from pathlib import Path
from queue import Queue
import struct
import subprocess
import sys
import time
import urllib.request
import zlib

import pytest

from desktop_app.application.use_cases.anki_flow import AnkiFlow, AnkiOutcome
from desktop_app.application.use_cases.anki_upsert import (
    AnkiFieldAction,
    AnkiImageAction,
    AnkiUpsertDecision,
    AnkiUpsertPreview,
)
from desktop_app.application.use_cases.anki_upsert_flow import AnkiUpsertCoordinator
from desktop_app.application.use_cases.settings_flow import SettingsFlow
from desktop_app.config import AnkiConfig, AnkiFieldMap, AppConfig, LanguageConfig
from desktop_app.infrastructure.anki import (
    DEFAULT_TIMEOUT_SECONDS,
    AnkiListResult,
    AnkiUpdateResult,
)
from desktop_app.infrastructure.anki.service import AnkiService
from desktop_app.infrastructure.anki.templates import (
    DEFAULT_BACK_TEMPLATE,
    DEFAULT_FRONT_TEMPLATE,
    DEFAULT_MODEL_CSS,
    DEFAULT_MODEL_FIELDS,
    DEFAULT_MODEL_NAME,
    MEMORY_MODEL_CSS,
    MEMORY_MODEL_FIELDS,
    MEMORY_MODEL_NAME,
    MEMORY_REVERSE_FRONT,
    MEMORY_REVERSE_BACK,
)
from desktop_app.infrastructure.services.runtime import AsyncRuntime
from desktop_app.platform.macos.ipc.protocol import (
    anki_decision_from_json,
    field_list_to_json,
    model_list_to_json,
)
from tests.fakes.anki_connect import FakeAnkiConnect, FakeAnkiState, Note
from translate_logic.models import Example, FieldValue, TranslationResult

FIELDS = AnkiFieldMap(
    word="word",
    translation="translation",
    example_en="example_en",
    definitions_en="definitions_en",
    image="image",
)


def _png(path: Path) -> Path:
    """A one-pixel PNG: the importer decodes the image before uploading it."""

    def chunk(kind: bytes, payload: bytes) -> bytes:
        body = kind + payload
        return (
            struct.pack(">I", len(payload)) + body + struct.pack(">I", zlib.crc32(body))
        )

    header = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
    pixels = zlib.compress(b"\x00\xff\x00\x00")
    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", pixels)
        + chunk(b"IEND", b"")
    )
    return path


def _result() -> TranslationResult:
    return TranslationResult(
        translation_ru=FieldValue.present("берег; банка"),
        definitions_en=("the land alongside a river",),
        examples=(Example("The bank is closed."), Example("We sat on the bank.")),
    )


@pytest.fixture
def anki() -> object:
    runtime = AsyncRuntime()
    runtime.start()
    with FakeAnkiConnect(FakeAnkiState()) as server:
        service = AnkiService(
            runtime, timeout_seconds=DEFAULT_TIMEOUT_SECONDS, base_url=server.url
        )
        try:
            yield server, AnkiFlow(service=service)
        finally:
            asyncio.run_coroutine_threadsafe(service.close(), runtime.loop).result(5)
            runtime.stop()


def _wait[T](future: Future[T]) -> T:
    return future.result(timeout=10)


def test_memory_model_is_opt_in_and_keeps_other_models(
    anki: tuple[FakeAnkiConnect, AnkiFlow], tmp_path: Path
) -> None:
    server, flow = anki
    server.state.models["Custom"] = ["Secret", "Clue"]
    assert _wait(flow.create_memory_model()).success
    assert server.state.models["Custom"] == ["Secret", "Clue"]
    assert server.state.models[MEMORY_MODEL_NAME] == MEMORY_MODEL_FIELDS
    payload = next(
        params for action, params in server.state.calls if action == "createModel"
    )
    templates = payload["cardTemplates"]
    assert payload["css"] == MEMORY_MODEL_CSS
    assert ".mc-front .mc-credit { display: none; }" in MEMORY_MODEL_CSS
    assert isinstance(templates, list)
    forward, reverse = templates
    assert isinstance(forward, dict) and isinstance(reverse, dict)
    assert isinstance(forward["Front"], str) and isinstance(forward["Back"], str)
    assert "{{image}}" not in forward["Front"] and "{{image}}" in forward["Back"]
    assert "{{hint:hint}}" in forward["Front"]
    assert (
        reverse["Front"] == MEMORY_REVERSE_FRONT
        and reverse["Back"] == MEMORY_REVERSE_BACK
    )
    assert "{{#reverse}}" in MEMORY_REVERSE_FRONT and "{{word}}" in MEMORY_REVERSE_BACK
    config = AnkiConfig(deck="English", model=MEMORY_MODEL_NAME, fields=FIELDS)
    image = _png(tmp_path / "memory.png")
    for word, enabled in (("bank", False), ("shore", True)):
        preview = _wait(flow.prepare_upsert(config, word, _result())).preview
        assert preview is not None
        decision = anki_decision_from_json(
            {
                "create_new": True,
                "image_path": str(image),
                "image_credit": (
                    "Author <name> · CC BY 4.0 · https://example.org/p?a=b&c=d · Adapted in Translator\n"
                    "Invalid · javascript:alert(1) · Adapted in Translator"
                ),
                "memory_hint": "Look <here>",
                "memory_reverse": enabled,
            }
        )
        assert (
            _wait(flow.apply_upsert(config, word, preview, decision)).outcome
            is AnkiOutcome.SUCCESS
        )
        note = next(
            note for note in server.state.notes.values() if note.fields["word"] == word
        )
        assert note.fields["hint"] == "Look &lt;here&gt;"
        assert "Author &lt;name&gt; · CC BY 4.0" in note.fields["image"]
        assert 'href="https://example.org/p?a=b&amp;c=d"' in note.fields["image"]
        assert note.fields["image"].count("href=") == 1
        assert word not in note.fields["image"]
        assert 'alt="Сцена для повторения"' in note.fields["image"]
        assert 'class="mc-credit"' in note.fields["image"]
        assert bool(note.fields.get("reverse")) is enabled
    assert all(action != "deleteModel" for action, _ in server.state.calls)


def test_missing_image_field_and_oversize_never_upload(
    anki: tuple[FakeAnkiConnect, AnkiFlow], tmp_path: Path
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview
    assert preview is not None
    image = _png(tmp_path / "memory.png")
    decision = anki_decision_from_json({"create_new": True, "image_path": str(image)})
    server.state.models[DEFAULT_MODEL_NAME].remove("image")
    result = _wait(flow.apply_upsert(config, "bank", preview, decision))
    assert result.outcome is AnkiOutcome.ERROR and "image" in (result.message or "")
    server.state.models[DEFAULT_MODEL_NAME].append("image")
    image.write_bytes(b"X" * (5 * 1024 * 1024 + 1))
    result = _wait(flow.apply_upsert(config, "bank", preview, decision))
    assert result.outcome is AnkiOutcome.ERROR and "5 MB" in (result.message or "")
    assert not server.state.media and not server.state.notes


def test_model_is_created_over_the_wire(anki: tuple[FakeAnkiConnect, AnkiFlow]) -> None:
    server, flow = anki

    result = _wait(
        flow.create_model(
            DEFAULT_MODEL_NAME,
            DEFAULT_MODEL_FIELDS,
            DEFAULT_FRONT_TEMPLATE,
            DEFAULT_BACK_TEMPLATE,
            DEFAULT_MODEL_CSS,
        )
    )

    assert result.error is None and result.success
    assert server.state.models[DEFAULT_MODEL_NAME] == DEFAULT_MODEL_FIELDS
    assert _wait(flow.model_names()).items == [DEFAULT_MODEL_NAME]
    assert _wait(flow.refresh_decks()).items == ["Default", "English"]


def _update_selection(*note_ids: int, image: Path | None = None) -> AnkiUpsertDecision:
    return AnkiUpsertDecision(
        create_new=False,
        target_note_ids=note_ids,
        translation_action=AnkiFieldAction.REPLACE_WITH_SELECTED,
        definitions_action=AnkiFieldAction.KEEP_EXISTING,
        examples_action=AnkiFieldAction.KEEP_EXISTING,
        image_action=AnkiImageAction.REPLACE_WITH_SELECTED,
        selected_translations=("updated only here",),
        selected_definitions_en=(),
        selected_examples_en=(),
        image_path=str(image) if image is not None else None,
    )


@pytest.mark.parametrize(
    "deck_a,deck_b",
    [
        ("A", "B"),
        ("Parent", "Parent::Child"),
        ("Parent::Child", "Parent"),
        ("current", "filtered"),
    ],
)
def test_same_word_can_be_added_to_each_exact_deck(
    anki: tuple[FakeAnkiConnect, AnkiFlow], deck_a: str, deck_b: str
) -> None:
    server, flow = anki
    server.state.decks.extend([deck_a, deck_b])
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    a = AnkiConfig(deck=deck_a, model=DEFAULT_MODEL_NAME, fields=FIELDS)
    b = AnkiConfig(deck=deck_b, model=DEFAULT_MODEL_NAME, fields=FIELDS)
    create = anki_decision_from_json({"create_new": True})

    for config in (a, b):
        preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview
        assert preview is not None and not preview.matches
        assert (
            _wait(flow.apply_upsert(config, "bank", preview, create)).outcome
            is AnkiOutcome.SUCCESS
        )

    note_a, note_b = server.state.notes.values()
    before_b = dict(note_b.fields)
    assert (note_a.deck, note_b.deck) == (deck_a, deck_b)
    preview_a = _wait(flow.prepare_upsert(a, "bank", _result())).preview
    preview_b = _wait(flow.prepare_upsert(b, "bank", _result())).preview
    assert preview_a is not None and [match.note_id for match in preview_a.matches] == [
        note_a.note_id
    ]
    assert preview_b is not None and [match.note_id for match in preview_b.matches] == [
        note_b.note_id
    ]

    for target, preview, decision in (
        (b, preview_a, _update_selection(note_a.note_id)),
        (b, preview_b, _update_selection(note_a.note_id, note_b.note_id)),
    ):
        assert (
            _wait(flow.apply_upsert(target, "bank", preview, decision)).outcome
            is AnkiOutcome.ERROR
        )
    assert all(action != "updateNoteFields" for action, _ in server.state.calls)

    duplicate = _wait(flow.apply_upsert(a, "bank", preview_a, create))
    assert duplicate.outcome is AnkiOutcome.DUPLICATE
    assert len(server.state.notes) == 2
    assert (
        _wait(
            flow.apply_upsert(a, "bank", preview_a, _update_selection(note_a.note_id))
        ).outcome
        is AnkiOutcome.UPDATED
    )
    assert note_a.fields["translation"] == "updated only here"
    assert note_b.fields == before_b
    adds = [
        params["note"] for action, params in server.state.calls if action == "addNote"
    ]
    for payload, deck in zip(adds, (deck_a, deck_b, deck_a), strict=True):
        assert isinstance(payload, dict)
        assert payload["options"] == {
            "allowDuplicate": False,
            "duplicateScope": "deck",
            "duplicateScopeOptions": {"deckName": deck, "checkChildren": False},
        }


def test_concurrent_add_loser_does_not_update_the_winner(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    drafts = [
        _wait(flow.prepare_upsert(config, "bank", _result())).preview for _ in range(2)
    ]
    applies = []
    for preview, translation in zip(drafts, ("first", "second"), strict=True):
        assert preview is not None and not preview.matches
        applies.append(
            flow.apply_upsert(
                config,
                "bank",
                preview,
                anki_decision_from_json(
                    {
                        "create_new": True,
                        "selected_translations": [translation],
                    }
                ),
            )
        )
    results = [_wait(apply).outcome for apply in applies]
    assert sorted(result.value for result in results) == ["duplicate", "success"]
    (note,) = server.state.notes.values()
    assert note.fields["translation"] == (
        "first" if results[0] is AnkiOutcome.SUCCESS else "second"
    )
    assert all(action != "updateNoteFields" for action, _ in server.state.calls)


def test_late_preview_cannot_replace_a_new_deck_choice(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    callbacks: Queue[Callable[[], None]] = Queue()
    coordinator = AnkiUpsertCoordinator(anki_flow=flow, dispatch=callbacks.put)
    ready: list[AnkiUpsertPreview] = []

    def prepare(deck: str) -> Callable[[], None]:
        coordinator.prepare_upsert(
            request_id=1,
            config=AnkiConfig(deck=deck, model=DEFAULT_MODEL_NAME, fields=FIELDS),
            original_text="bank",
            result=_result(),
            examples_override=None,
            is_request_active=lambda _: True,
            on_ready=ready.append,
            set_anki_available=lambda _: None,
            notify=lambda _: pytest.fail("Preview failed"),
        )
        return callbacks.get(timeout=5)

    first = prepare("Default")
    second = prepare("English")
    third = prepare("Default")
    third()
    second()
    first()
    assert [preview.config.deck for preview in ready] == ["Default"]


@pytest.mark.parametrize(
    "change", ["shared", "child", "moved", "recreated", "filtered"]
)
def test_apply_rechecks_membership_after_preview(
    anki: tuple[FakeAnkiConnect, AnkiFlow], change: str
) -> None:
    server, flow = anki
    server.state.decks.extend(["English::Child", "Review"])
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    _wait(flow.add_note(config, "bank", _result(), lambda _: None))
    (note,) = server.state.notes.values()
    original = dict(note.fields)
    preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview
    assert preview is not None and preview.matches

    if change == "shared":
        note.other_decks = ("Default",)
    elif change == "child":
        note.deck = "English::Child"
    elif change == "moved":
        note.deck = "Default"
    elif change == "filtered":
        note.filtered_deck = "Review"
    else:
        server.state.deck_ids["English"] += 100

    if change in {"shared", "filtered"}:
        conflict = _wait(flow.prepare_upsert(config, "bank", _result()))
        assert conflict.preview is None and conflict.error is not None
        assert "another deck or a filtered deck" in (conflict.error.message or "")
        different_word = _wait(flow.prepare_upsert(config, "shore", _result())).preview
        assert different_word is not None and not different_word.matches

    result = _wait(
        flow.apply_upsert(config, "bank", preview, _update_selection(note.note_id))
    )
    assert result.outcome is AnkiOutcome.ERROR
    assert note.fields == original
    assert all(action != "updateNoteFields" for action, _ in server.state.calls)


def test_apply_rechecks_membership_after_media_upload(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    _wait(flow.add_note(config, "bank", _result(), lambda _: None))
    (note,) = server.state.notes.values()
    original = dict(note.fields)
    preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview
    assert preview is not None and preview.matches

    store = AnkiService.store_media_path

    def store_after_move(
        service: AnkiService, path: str, filename: str
    ) -> Future[AnkiUpdateResult]:
        note.deck = "Default"
        return store(service, path, filename)

    monkeypatch.setattr(AnkiService, "store_media_path", store_after_move)
    decision = _update_selection(note.note_id, image=_png(tmp_path / "shot.png"))
    result = _wait(flow.apply_upsert(config, "bank", preview, decision))
    assert result.outcome is AnkiOutcome.ERROR
    assert note.fields == original
    assert any(action == "storeMediaFile" for action, _ in server.state.calls)
    assert all(action != "updateNoteFields" for action, _ in server.state.calls)


@pytest.mark.parametrize("with_image", [False, True])
def test_add_rejects_recreated_deck(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    with_image: bool,
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview
    assert preview is not None and not preview.matches
    image_path = None

    def replace_deck() -> None:
        server.state.deck_ids[config.deck] += 100

    if with_image:
        image_path = str(_png(tmp_path / "shot.png"))
        store = AnkiService.store_media_path

        def store_after_deck_replacement(
            service: AnkiService, path: str, filename: str
        ) -> Future[AnkiUpdateResult]:
            replace_deck()
            return store(service, path, filename)

        monkeypatch.setattr(
            AnkiService, "store_media_path", store_after_deck_replacement
        )
    else:
        replace_deck()

    decision = anki_decision_from_json({"create_new": True, "image_path": image_path})
    result = _wait(flow.apply_upsert(config, "bank", preview, decision))
    assert result.outcome is AnkiOutcome.ERROR
    assert "deck changed" in (result.message or "")
    assert not server.state.notes
    assert all(action != "addNote" for action, _ in server.state.calls)


def test_add_then_duplicate_then_merge_and_image(
    anki: tuple[FakeAnkiConnect, AnkiFlow], tmp_path: Path
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)

    # 1. A fresh note is created with the mapped fields.
    outcomes: list[AnkiOutcome] = []
    _wait(
        flow.add_note(config, "bank", _result(), lambda r: outcomes.append(r.outcome))
    )
    assert outcomes == [AnkiOutcome.SUCCESS]
    assert [note.deck for note in server.state.notes.values()] == ["English"]
    stored = next(iter(server.state.notes.values())).fields
    assert stored["word"] == "bank"
    assert "берег" in stored["translation"]
    assert 'The <mark class="hl">bank</mark> is closed.' in stored["example_en"]
    assert "the land alongside a river" in stored["definitions_en"]

    # 2. Preparing again finds the existing note instead of blindly adding.
    preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview
    assert preview is not None
    assert [match.word for match in preview.matches] == ["bank"]
    note_id = preview.matches[0].note_id

    # 3. Merging appends only what is missing, and the image is uploaded.
    image = _png(tmp_path / "shot.png")
    decision = AnkiUpsertDecision(
        create_new=False,
        target_note_ids=(note_id,),
        translation_action=AnkiFieldAction.MERGE_UNIQUE_SELECTED,
        definitions_action=AnkiFieldAction.KEEP_EXISTING,
        examples_action=AnkiFieldAction.MERGE_UNIQUE_SELECTED,
        image_action=AnkiImageAction.REPLACE_WITH_SELECTED,
        selected_translations=("отмель",),
        selected_definitions_en=(),
        selected_examples_en=("A new sentence about the bank.",),
        image_path=str(image),
    )

    applied = _wait(
        flow.apply_upsert(
            config=config, original_text="bank", preview=preview, decision=decision
        )
    )

    assert applied.outcome in {AnkiOutcome.UPDATED, AnkiOutcome.SUCCESS}, (
        applied.message
    )
    merged = server.state.notes[note_id].fields
    assert "отмель" in merged["translation"]
    assert "берег" in merged["translation"], "merge must not drop what was there"
    # Examples reach Anki with the query term highlighted, and the merge keeps
    # what was already on the note.
    assert (
        'A new sentence about the <mark class="hl">bank</mark>.' in merged["example_en"]
    )
    assert 'The <mark class="hl">bank</mark> is closed.' in merged["example_en"]
    assert server.state.media, "the image was never uploaded"
    filename = next(iter(server.state.media))
    assert filename.endswith(".png")
    assert f'<img src="{filename}"' in merged["image"]
    assert 'alt="bank"' in merged["image"], "the alt text carries the headword"
    # The bytes the app uploaded are the bytes of the file it was given.
    assert server.state.media[filename] == image.read_bytes()

    actions = [action for action, _ in server.state.calls]
    assert "storeMediaFile" in actions
    assert "updateNoteFields" in actions


def test_manual_values_in_the_existing_ipc_decision_create_and_merge_one_example(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    result = _result()
    preview = _wait(flow.prepare_upsert(config, "bank", result)).preview
    assert preview is not None
    example = "The bank was quiet. — My own usage note."
    decision = anki_decision_from_json(
        {
            "create_new": True,
            "selected_translations": ["отмель"],
            "selected_definitions_en": ["A manually entered definition"],
            "selected_examples_en": [example],
        }
    )
    assert (
        _wait(flow.apply_upsert(config, "bank", preview, decision)).outcome
        is AnkiOutcome.SUCCESS
    )
    note = next(iter(server.state.notes.values()))
    assert note.fields["translation"] == "отмель"
    assert "A manually entered definition" in note.fields["definitions_en"]
    assert note.fields["example_en"] == (
        'The <mark class="hl">bank</mark> was quiet. — My own usage note.'
    )

    update = anki_decision_from_json(
        {
            "target_note_ids": [note.note_id],
            "examples_action": AnkiFieldAction.MERGE_UNIQUE_SELECTED.value,
            "selected_examples_en": [example, "Another sentence. — Another note."],
        }
    )
    for outcome in (AnkiOutcome.UPDATED, AnkiOutcome.UNCHANGED):
        refreshed = _wait(flow.prepare_upsert(config, "bank", result)).preview
        assert refreshed is not None
        assert (
            _wait(flow.apply_upsert(config, "bank", refreshed, update)).outcome
            is outcome
        )
    assert note.fields["example_en"].split("<br>") == [
        'The <mark class="hl">bank</mark> was quiet. — My own usage note.',
        "Another sentence. — Another note.",
    ]


def test_unavailable_backend_is_reported_not_raised(tmp_path: Path) -> None:
    runtime = AsyncRuntime()
    runtime.start()
    # Nothing is listening on this port.
    service = AnkiService(runtime, timeout_seconds=1.0, base_url="http://127.0.0.1:1")
    flow = AnkiFlow(service=service)
    try:
        decks = _wait(flow.refresh_decks())
        assert decks.error is not None and decks.items == []
        preview = _wait(
            flow.prepare_upsert(
                AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS),
                "bank",
                _result(),
            )
        )
        assert preview.error is not None or preview.preview is not None
    finally:
        asyncio.run_coroutine_threadsafe(service.close(), runtime.loop).result(5)
        runtime.stop()


def test_repeated_merge_preserves_formatted_example_boundaries(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    result = _result()
    _wait(flow.add_note(config, "bank", result, lambda _: None))
    note = next(iter(server.state.notes.values()))
    original_fields = dict(note.fields)
    preview = _wait(flow.prepare_upsert(config, "bank", result)).preview
    assert preview is not None
    decision = AnkiUpsertDecision(
        create_new=False,
        target_note_ids=(note.note_id,),
        translation_action=AnkiFieldAction.MERGE_UNIQUE_SELECTED,
        definitions_action=AnkiFieldAction.MERGE_UNIQUE_SELECTED,
        examples_action=AnkiFieldAction.MERGE_UNIQUE_SELECTED,
        image_action=AnkiImageAction.KEEP_EXISTING,
        selected_translations=preview.values.translations,
        selected_definitions_en=preview.values.definitions_en,
        selected_examples_en=preview.values.examples_en,
    )
    for _ in range(2):
        outcome = _wait(
            flow.apply_upsert(
                config=config, original_text="bank", preview=preview, decision=decision
            )
        )
        assert outcome.outcome is AnkiOutcome.UNCHANGED
        assert note.fields == original_fields
    assert not any(action == "updateNoteFields" for action, _ in server.state.calls)


def test_action_failure_surfaces_as_an_error(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    server, flow = anki
    server.state.fail_action = "modelNames"

    result = _wait(flow.model_names())

    assert result.error is not None
    assert result.items == []


def test_empty_lists_are_answers_not_protocol_errors(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    """A profile with no models, and a word that matches nothing, are normal.

    Both used to come back as "Invalid AnkiConnect response", because the guard
    that catches a malformed payload also fired on a legitimate empty list. The
    second case is the common one: every word added for the first time makes
    `findNotes` return `[]`.
    """
    server, flow = anki
    assert server.state.models == {}

    models = _wait(flow.model_names())
    assert models == AnkiListResult(items=[], error=None)

    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)

    preview = _wait(flow.prepare_upsert(config, "unseen", _result()))

    assert preview.error is None
    assert preview.preview is not None
    assert preview.preview.matches == ()
    assert preview.preview.available_fields == tuple(DEFAULT_MODEL_FIELDS)


def test_the_stand_in_can_be_served_standalone() -> None:
    """`python -m tests.fakes.anki_connect` is how a machine without Anki

    drives the real flow: it prints the URL to feed to `ANKI_CONNECT_URL`.
    """
    proc = subprocess.Popen(
        [sys.executable, "-m", "tests.fakes.anki_connect"],
        cwd=Path(__file__).resolve().parents[1],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    try:
        assert proc.stdout is not None
        line = proc.stdout.readline().strip()
        assert line.startswith("ANKI_CONNECT_URL=http://127.0.0.1:")
        url = line.split("=", 1)[1]
        request = urllib.request.Request(
            url,
            data=json.dumps({"action": "modelNames", "version": 6}).encode(),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(request, timeout=5) as response:
            payload = json.loads(response.read())
        # A model is pre-created so the flow has something to add notes to.
        assert payload["error"] is None
        assert payload["result"] == [DEFAULT_MODEL_NAME]
    finally:
        proc.terminate()
        proc.wait(timeout=10)


def test_only_notes_in_the_apps_own_field_shape_are_matched(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    """Matching keys on the configured field name, so a hand-made note is missed.

    That is the right call — the app cannot know that a field called `Word`
    holds the headword — but it has a consequence worth stating: pointed at an
    existing hand-made deck, the app adds new notes instead of updating the
    ones already there.
    """
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    server.state.notes[999] = Note(
        999, DEFAULT_MODEL_NAME, "English", {"Word": "bank", "Translation": "берег"}
    )
    server.state.notes[1000] = Note(
        1000, DEFAULT_MODEL_NAME, "English", {"word": "bank", "translation": "старый"}
    )
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)

    preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview

    assert preview is not None
    assert [match.note_id for match in preview.matches] == [1000]
    # Both notes were fetched, but the field list dedupes case-insensitively,
    # so the sheet offers `word` once instead of `word` and `Word` as two.
    assert preview.available_fields == tuple(DEFAULT_MODEL_FIELDS)
    assert "Word" not in preview.available_fields


def test_merge_keeps_what_was_on_the_note(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    server.state.notes[1000] = Note(
        1000,
        DEFAULT_MODEL_NAME,
        "English",
        {"word": "bank", "translation": "старый перевод"},
    )
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=FIELDS)
    preview = _wait(flow.prepare_upsert(config, "bank", _result())).preview
    assert preview is not None

    applied = _wait(
        flow.apply_upsert(
            config=config,
            original_text="bank",
            preview=preview,
            decision=AnkiUpsertDecision(
                create_new=False,
                target_note_ids=(1000,),
                translation_action=AnkiFieldAction.MERGE_UNIQUE_SELECTED,
                definitions_action=AnkiFieldAction.KEEP_EXISTING,
                examples_action=AnkiFieldAction.KEEP_EXISTING,
                image_action=AnkiImageAction.KEEP_EXISTING,
                selected_translations=("берег",),
                selected_definitions_en=(),
                selected_examples_en=(),
                image_path=None,
            ),
        )
    )

    assert applied.outcome is AnkiOutcome.UPDATED, applied.message
    merged = server.state.notes[1000].fields["translation"]
    assert merged == "старый перевод; берег"


def _runtime(flow: AnkiFlow) -> AsyncRuntime:
    assert isinstance(flow.service, AnkiService)
    return flow.service.runtime


def test_model_fields_come_from_anki_and_say_when_they_cannot(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    """A mistyped field name should be visible where it is typed.

    The capability existed on the service and nothing called it: saving
    answered "Settings saved." and the typo surfaced later, when a card was
    added. This is the read that lets a client compare.
    """
    server, flow = anki
    server.state.models["Translator"] = ["Word", "Translation", "Example"]

    def ask(model: str, *, use: AnkiFlow = flow) -> AnkiListResult:
        config = AnkiConfig(deck="English", model=model, fields=FIELDS)
        settings = SettingsFlow(
            config=AppConfig(
                languages=LanguageConfig(source="en", target="ru"), anki=config
            ),
            runtime=_runtime(use),
            anki_flow=use,
            on_save=lambda _: None,
        )
        received: list[AnkiListResult] = []
        settings.list_model_fields(received.append)
        deadline = time.monotonic() + DEFAULT_TIMEOUT_SECONDS + 5
        while not received and time.monotonic() < deadline:
            time.sleep(0.02)
        assert received, "list_model_fields never answered"
        return received[0]

    named = ask("Translator")
    assert named.items == ["Word", "Translation", "Example"]
    assert named.error is None

    # No note type configured: nobody to ask, and the caller must be told so
    # rather than shown an empty list it might read as "no fields".
    unset = ask("")
    assert unset.items == []
    assert unset.error == "No note type is configured."


def test_model_fields_tells_a_closed_anki_from_an_unknown_note_type(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    """Both answer with no fields, and the client must not treat them alike.

    An empty list is read as "nothing to compare against", so a shape that
    quietly drifted to empty would look exactly like healthy ignorance and
    never surface. These two states pin the difference: only one carries an
    error, and the other is why an empty list can never mean "no fields".
    """
    server, flow = anki
    server.state.models["Translator"] = ["Word", "Translation"]

    def ask(use: AnkiFlow, model: str) -> AnkiListResult:
        settings = SettingsFlow(
            config=AppConfig(
                languages=LanguageConfig(source="en", target="ru"),
                anki=AnkiConfig(deck="English", model=model, fields=FIELDS),
            ),
            runtime=_runtime(use),
            anki_flow=use,
            on_save=lambda _: None,
        )
        received: list[AnkiListResult] = []
        settings.list_model_fields(received.append)
        deadline = time.monotonic() + DEFAULT_TIMEOUT_SECONDS + 5
        while not received and time.monotonic() < deadline:
            time.sleep(0.02)
        assert received, "list_model_fields never answered"
        return received[0]

    # A note type that does not exist answers exactly like one with no fields.
    unknown = ask(flow, "NoSuchNoteType")
    assert unknown.items == []
    assert unknown.error is None

    # Anki closed: same empty list, but the reason is there to be read.
    down = AnkiService(
        _runtime(flow), timeout_seconds=1.0, base_url="http://127.0.0.1:1"
    )
    try:
        unreachable = ask(AnkiFlow(service=down), "Translator")
    finally:
        asyncio.run_coroutine_threadsafe(down.close(), down.runtime.loop).result(5)
    assert unreachable.items == []
    assert unreachable.error is not None
    assert unreachable.error.startswith("AnkiConnect error:"), unreachable.error


def _settings_flow(
    flow: AnkiFlow, model: str, saved: list[AppConfig] | None = None
) -> SettingsFlow:
    return SettingsFlow(
        config=AppConfig(
            languages=LanguageConfig(source="en", target="ru"),
            anki=AnkiConfig(deck="English", model=model, fields=FIELDS),
        ),
        runtime=_runtime(flow),
        anki_flow=flow,
        on_save=(saved.append if saved is not None else lambda _: None),
    )


def _collect[T](
    start: Callable[[Callable[[T], None]], None], count: int = 1
) -> list[T]:
    received: list[T] = []
    start(received.append)
    deadline = time.monotonic() + DEFAULT_TIMEOUT_SECONDS + 5
    while len(received) < count and time.monotonic() < deadline:
        time.sleep(0.02)
    assert len(received) >= count, "never answered"
    return received


def test_model_names_list_the_collections_note_types(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    """The note types a settings pane offers are the ones Anki really has.

    Two callers at once (the Anki pane and the Add to Anki window) share one
    question instead of the second being told to wait.
    """
    server, flow = anki
    server.state.models["Basic"] = ["Front", "Back"]
    server.state.models["Translator"] = list(DEFAULT_MODEL_FIELDS)
    settings = _settings_flow(flow, "Translator")

    def ask_twice(reply: Callable[[AnkiListResult], None]) -> None:
        settings.list_model_names(reply)
        settings.list_model_names(reply)

    first, second = _collect(ask_twice, count=2)
    assert sorted(first.items) == ["Basic", "Translator"]
    assert first.error is None
    assert second == first

    down = AnkiService(
        _runtime(flow), timeout_seconds=1.0, base_url="http://127.0.0.1:1"
    )
    try:
        closed = _collect(_settings_flow(AnkiFlow(service=down), "").list_model_names)
    finally:
        asyncio.run_coroutine_threadsafe(down.close(), down.runtime.loop).result(5)
    assert closed[0].items == []
    assert closed[0].error is not None


def test_a_chosen_note_type_survives_the_status_check(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    """Picking "Basic" must not be undone by the next `anki.status`.

    The app's own note type is adopted when nothing usable is configured, and
    only then: before, every status check replaced any other choice with it.
    """
    server, flow = anki
    server.state.models["Basic"] = ["Front", "Back"]
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)

    saved: list[AppConfig] = []
    chosen = _settings_flow(flow, "Basic", saved)
    _collect(chosen.get_anki_status)
    assert chosen.config.anki.model == "Basic"
    assert saved == []

    adopted: list[AppConfig] = []
    unset = _settings_flow(flow, "", adopted)
    _collect(unset.get_anki_status)
    assert unset.config.anki.model == DEFAULT_MODEL_NAME
    assert adopted and adopted[-1].anki.model == DEFAULT_MODEL_NAME

    dangling: list[AppConfig] = []
    gone = _settings_flow(flow, "Deleted Type", dangling)
    _collect(gone.get_anki_status)
    assert gone.config.anki.model == DEFAULT_MODEL_NAME


def test_model_list_json_keeps_the_two_keys_a_client_reads() -> None:
    named = model_list_to_json(
        AnkiListResult(items=["Basic", "Translator"], error=None)
    )
    assert named == {"models": ["Basic", "Translator"], "error": None}

    failed = model_list_to_json(AnkiListResult(items=[], error="AnkiConnect error: x"))
    assert failed == {"models": [], "error": "AnkiConnect error: x"}


def test_field_list_json_keeps_the_two_keys_a_client_reads() -> None:
    """The wire shape, not just the flow behind it.

    A client reads an empty `fields` as "nothing to compare against", so a
    renamed or dropped key would arrive as silence rather than as an error.
    """
    named = field_list_to_json(AnkiListResult(items=["Word", "Image"], error=None))
    assert named == {"fields": ["Word", "Image"], "error": None}

    failed = field_list_to_json(AnkiListResult(items=[], error="AnkiConnect error: x"))
    assert failed == {"fields": [], "error": "AnkiConnect error: x"}


def test_available_fields_is_what_the_sheet_offers_not_what_anki_has(
    anki: tuple[FakeAnkiConnect, AnkiFlow],
) -> None:
    """A configured name absent from the note type belongs in this list.

    The name invites the opposite reading, and reading it as the note type's
    fields is how it misleads: it is the union of what this app would write and
    what the matched note already carries. Turning it into a model-derived list
    would empty the sheet of the very row a misconfigured name needs.
    """
    server, flow = anki
    server.state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    server.state.notes[1000] = Note(
        1000, DEFAULT_MODEL_NAME, "English", {"word": "cat", "translation": "кот"}
    )
    misconfigured = AnkiFieldMap(
        word="Woord",
        translation="translation",
        example_en="example_en",
        definitions_en="definitions_en",
        image="image",
    )
    config = AnkiConfig(deck="English", model=DEFAULT_MODEL_NAME, fields=misconfigured)

    preview = _wait(flow.prepare_upsert(config, "cat", _result())).preview

    assert preview is not None
    assert "Woord" in preview.available_fields, "the sheet must show what it writes"
    assert "word" in preview.available_fields, "and what the note already has"
    # The note type itself never said "Woord"; anki.model_fields is for that.
    assert "Woord" not in server.state.models[DEFAULT_MODEL_NAME]
