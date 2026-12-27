"""An in-process AnkiConnect stand-in.

Anki cannot be installed on a build machine, yet the add/update/merge/image flow
is the part of this project most likely to break silently: it spans field
mapping, HTML shaping, duplicate detection and media upload. This serves the
real AnkiConnect wire protocol over a local socket so the whole flow can be
driven end to end.

Only the actions the client actually calls are implemented; anything else comes
back as an error, the same way a version mismatch would.
"""

from __future__ import annotations

import base64
from dataclasses import dataclass, field
import json
import re
from threading import Thread
from typing import Final, cast
from http.server import BaseHTTPRequestHandler, HTTPServer

EXPECTED_VERSION: Final[int] = 6

type JsonValue = (
    str | int | float | bool | None | list["JsonValue"] | dict[str, "JsonValue"]
)
type JsonObject = dict[str, JsonValue]


def _as_object(value: JsonValue | None) -> JsonObject:
    if not isinstance(value, dict):
        return {}
    return value


def _as_str(value: JsonValue | None) -> str:
    return value if isinstance(value, str) else ""


def _as_int(value: JsonValue | None) -> int:
    return value if isinstance(value, int) and not isinstance(value, bool) else 0


def _as_list(value: JsonValue | None) -> list[JsonValue]:
    return value if isinstance(value, list) else []


@dataclass
class Note:
    note_id: int
    model: str
    deck: str
    fields: dict[str, str]
    other_decks: tuple[str, ...] = ()
    filtered_deck: str | None = None

    @property
    def card_decks(self) -> tuple[str, ...]:
        return (self.deck, *self.other_decks)


@dataclass
class FakeAnkiState:
    decks: list[str] = field(default_factory=lambda: ["Default", "English"])
    deck_ids: dict[str, int] = field(default_factory=dict)
    models: dict[str, list[str]] = field(default_factory=lambda: {})
    notes: dict[int, Note] = field(default_factory=lambda: {})
    media: dict[str, bytes] = field(default_factory=lambda: {})
    calls: list[tuple[str, JsonObject]] = field(default_factory=lambda: [])
    fail_action: str | None = None
    next_id: int = 1500000000000

    def add_note(
        self, deck: str, model: str, fields: dict[str, str], options: JsonObject
    ) -> int:
        if options.get("allowDuplicate") is not True:
            scope = _as_object(options.get("duplicateScopeOptions"))
            scope_deck = _as_str(scope.get("deckName")) or deck
            for note in self.notes.values():
                if options.get("duplicateScope") == "deck" and not any(
                    name == scope_deck
                    or (
                        scope.get("checkChildren") is True
                        and name.startswith(f"{scope_deck}::")
                    )
                    for name in note.card_decks
                ):
                    continue
                first = next(iter(note.fields.values()), "")
                if note.model == model and first == next(iter(fields.values()), ""):
                    raise DuplicateNote
        note_id = self.next_id
        self.next_id += 1
        self.notes[note_id] = Note(note_id, model, deck, dict(fields))
        return note_id

    def current_deck_ids(self) -> dict[str, int]:
        for deck in self.decks:
            if deck not in self.deck_ids:
                self.deck_ids[deck] = max(self.deck_ids.values(), default=0) + 1
        return {deck: self.deck_ids[deck] for deck in self.decks}


class DuplicateNote(Exception):
    pass


class _Handler(BaseHTTPRequestHandler):
    state: FakeAnkiState

    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return

    def do_POST(self) -> None:  # noqa: N802
        length = int(self.headers.get("Content-Length", "0"))
        try:
            decoded = cast(
                JsonValue, json.loads(self.rfile.read(length).decode("utf-8"))
            )
        except (json.JSONDecodeError, UnicodeDecodeError):
            self._reply({"result": None, "error": "invalid request"})
            return
        request = _as_object(decoded)
        action = _as_str(request.get("action"))
        params = _as_object(request.get("params"))
        self.state.calls.append((action, dict(params)))
        if self.state.fail_action == action:
            self._reply({"result": None, "error": f"{action} failed"})
            return
        if _as_int(request.get("version")) != EXPECTED_VERSION:
            self._reply({"result": None, "error": "unsupported version"})
            return
        try:
            self._reply({"result": self._dispatch(action, params), "error": None})
        except DuplicateNote:
            self._reply(
                {
                    "result": None,
                    "error": "cannot create note because it is a duplicate",
                }
            )
        except KeyError as exc:
            self._reply({"result": None, "error": f"unsupported action: {exc}"})

    def _dispatch(self, action: str, params: JsonObject) -> JsonValue:
        state = self.state
        if action == "deckNames":
            return list(state.decks)
        if action == "deckNamesAndIds":
            return {name: deck_id for name, deck_id in state.current_deck_ids().items()}
        if action == "modelNames":
            return list(state.models)
        if action == "modelFieldNames":
            return list(state.models.get(_as_str(params.get("modelName")), []))
        if action == "createModel":
            name = _as_str(params.get("modelName"))
            state.models[name] = [
                _as_str(item) for item in _as_list(params.get("inOrderFields"))
            ]
            return {"name": name}
        if action == "addField":
            model = _as_str(params.get("modelName"))
            state.models.setdefault(model, []).append(_as_str(params.get("fieldName")))
            return None
        if action == "deleteModel":
            state.models.pop(_as_str(params.get("modelName")), None)
            return None
        if action == "findNotes":
            query = _as_str(params.get("query"))
            deck_ids = state.current_deck_ids()
            return [
                note.note_id
                for note in state.notes.values()
                if _matches(note, query, deck_ids)
            ]
        if action == "notesInfo":
            ids = [_as_int(item) for item in _as_list(params.get("notes"))]
            return [
                {
                    "noteId": note.note_id,
                    "modelName": note.model,
                    "tags": [],
                    "fields": {
                        name: {"value": value, "order": index}
                        for index, (name, value) in enumerate(note.fields.items())
                    },
                }
                for note_id in ids
                if (note := state.notes.get(note_id)) is not None
            ]
        if action == "addNote":
            payload = _as_object(params.get("note"))
            fields = _as_object(payload.get("fields"))
            return state.add_note(
                _as_str(payload.get("deckName")),
                _as_str(payload.get("modelName")),
                {name: _as_str(value) for name, value in fields.items()},
                _as_object(payload.get("options")),
            )
        if action == "updateNoteFields":
            payload = _as_object(params.get("note"))
            target = state.notes.get(_as_int(payload.get("id")))
            if target is None:
                raise KeyError("note not found")
            for name, value in _as_object(payload.get("fields")).items():
                target.fields[name] = _as_str(value)
            return None
        if action == "storeMediaFile":
            # The client base64-encodes the bytes; it never sends a path.
            filename = _as_str(params.get("filename"))
            state.media[filename] = base64.b64decode(_as_str(params.get("data")))
            return filename
        raise KeyError(action)

    def _reply(self, payload: JsonObject) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


_QUERY_TOKEN = re.compile(r'(\w+):"((?:[^"\\]|\\.)*)"|(\w+):(\S+)')


def _matches(note: Note, query: str, deck_ids: dict[str, int]) -> bool:
    """Anki search syntax, the subset the client emits.

    Queries look like `deck:"English" note:"Translator" word:"bank"`, so the
    quotes must be parsed, not stripped: splitting on whitespace first turns
    `note:"Translator"` into an empty value and matches nothing.
    """
    outside = re.fullmatch(r"nid:([0-9,]+) \(-did:([0-9]+) or deck:filtered\)", query)
    if outside is not None:
        return str(note.note_id) in outside[1].split(",") and (
            note.filtered_deck is not None
            or any(deck_ids.get(name) != int(outside[2]) for name in note.card_decks)
        )
    for match in _QUERY_TOKEN.finditer(query):
        key = match.group(1) or match.group(3)
        value = match.group(2) if match.group(1) else match.group(4)
        value = re.sub(r'\\(["\\*_])', r"\1", value)
        if key == "note":
            if note.model.casefold() != value.casefold():
                return False
        elif key == "deck":
            if not any(
                name == value or name.startswith(f"{value}::")
                for name in note.card_decks
            ):
                return False
        elif key == "did":
            decks = (*note.card_decks, note.filtered_deck or "")
            if not any(deck_ids.get(name) == int(value) for name in decks):
                return False
        elif key == "nid":
            if str(note.note_id) not in value.split(","):
                return False
        elif note.fields.get(key, "") != value:
            return False
    return True


class FakeAnkiConnect:
    """Serves the protocol on 127.0.0.1 with an ephemeral port."""

    def __init__(self, state: FakeAnkiState | None = None) -> None:
        self.state = state or FakeAnkiState()
        handler: type[_Handler] = type("_Bound", (_Handler,), {"state": self.state})
        self._server = HTTPServer(("127.0.0.1", 0), handler)
        self._thread = Thread(target=self._server.serve_forever, daemon=True)

    @property
    def url(self) -> str:
        host, port = self._server.server_address[:2]
        assert isinstance(host, str) and isinstance(port, int)
        return f"http://{host}:{port}"

    def __enter__(self) -> "FakeAnkiConnect":
        self._thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=2)


def _serve() -> int:
    """Run the stand-in until interrupted, printing its URL.

        uv run --frozen python -m tests.fakes.anki_connect
        ANKI_CONNECT_URL=<printed url> scripts/run_backend_macos.sh

    Lets the whole add/upsert flow be driven through the daemon on a machine
    where Anki cannot be installed.
    """
    import argparse
    import time

    from desktop_app.infrastructure.anki.templates import (
        DEFAULT_MODEL_FIELDS,
        DEFAULT_MODEL_NAME,
    )

    parser = argparse.ArgumentParser(description="Fake AnkiConnect for manual runs")
    parser.add_argument(
        "--no-model",
        action="store_true",
        help="start with no models, so createModel has something to do",
    )
    args = parser.parse_args()

    state = FakeAnkiState()
    if not args.no_model:
        state.models[DEFAULT_MODEL_NAME] = list(DEFAULT_MODEL_FIELDS)
    with FakeAnkiConnect(state) as server:
        print(f"ANKI_CONNECT_URL={server.url}", flush=True)
        try:
            while True:
                time.sleep(0.5)
        except KeyboardInterrupt:
            pass
        finally:
            print(f"\nactions: {[action for action, _ in state.calls]}", flush=True)
            for note in state.notes.values():
                print(f"note {note.note_id}: {note.fields}", flush=True)
            if state.media:
                print(f"media: {sorted(state.media)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(_serve())
