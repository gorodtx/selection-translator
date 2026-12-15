from __future__ import annotations

from collections.abc import Callable
from concurrent.futures import Future
from typing import Protocol

from desktop_app.application.history import HistoryItem
from desktop_app.application.examples_state import EntryExamplesState
from desktop_app.infrastructure.anki import (
    AnkiAddResult,
    AnkiCreateModelResult,
    AnkiIdListResult,
    AnkiListResult,
    AnkiNoteDetailsResult,
    AnkiUpdateResult,
)
from translate_logic.models import Example, TranslationResult


class TranslatorPort(Protocol):
    def get_cached(
        self, text: str, source_lang: str, target_lang: str
    ) -> TranslationResult | None: ...

    def translate(
        self,
        text: str,
        lookup_text: str,
        source_lang: str,
        target_lang: str,
        on_partial: Callable[[TranslationResult], None] | None = None,
    ) -> Future[TranslationResult]: ...

    def refresh_examples(
        self,
        lookup_text: str,
        *,
        limit: int,
    ) -> Future[tuple[Example, ...]]: ...


class HistoryPort(Protocol):
    def add(
        self,
        text: str,
        lookup_text: str,
        result: TranslationResult,
    ) -> HistoryItem: ...

    def get(self, entry_id: int) -> HistoryItem | None: ...

    def find_by_text(self, text: str) -> HistoryItem | None: ...

    def update_examples(
        self,
        entry_id: int,
        examples_state: EntryExamplesState,
    ) -> HistoryItem | None: ...

    def snapshot(self) -> list[HistoryItem]: ...


class AnkiPort(Protocol):
    def deck_names(self) -> Future[AnkiListResult]: ...

    def model_names(self) -> Future[AnkiListResult]: ...

    def model_field_names(self, model: str) -> Future[AnkiListResult]: ...

    def find_deck_notes(
        self,
        deck: str,
        model: str,
        *,
        note_ids: tuple[int, ...] = (),
        expected_deck_id: int | None = None,
    ) -> Future[AnkiIdListResult]: ...

    def note_details(self, note_ids: list[int]) -> Future[AnkiNoteDetailsResult]: ...

    def add_note(
        self,
        deck: str,
        model: str,
        fields: dict[str, str],
        *,
        expected_deck_id: int | None = None,
    ) -> Future[AnkiAddResult]: ...

    def update_note_fields(
        self, note_id: int, fields: dict[str, str]
    ) -> Future[AnkiUpdateResult]: ...

    def store_media_path(
        self, local_path: str, filename: str
    ) -> Future[AnkiUpdateResult]: ...

    def add_field(self, model: str, field_name: str) -> Future[AnkiUpdateResult]: ...

    def delete_model(self, model: str) -> Future[AnkiUpdateResult]: ...

    def create_model(
        self,
        model_name: str,
        fields: list[str],
        front: str,
        back: str,
        css: str,
    ) -> Future[AnkiCreateModelResult]: ...
