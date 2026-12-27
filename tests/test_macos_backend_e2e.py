"""End-to-end coverage for the macOS backend over a real Unix socket.

These tests start the daemon in-process (no subprocess, no network, no Anki)
and drive it through the wire protocol exactly as the SwiftUI shell does.
"""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Callable
from concurrent.futures import Future
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
import json
from pathlib import Path
import tempfile
from typing import cast

import pytest

from desktop_app.application.dispatch import call_inline
from desktop_app.application.ports.interfaces import AnkiPort, TranslatorPort
from desktop_app.application.use_cases.anki_flow import AnkiFlow
from desktop_app.application.use_cases.translation_flow import TranslationFlow
from desktop_app.config import AnkiConfig, AnkiFieldMap, AppConfig, LanguageConfig
from desktop_app.infrastructure.anki.client import (
    AnkiAddResult,
    AnkiIdListResult,
    AnkiListResult,
)
from desktop_app.infrastructure.services import translation_service
from desktop_app.infrastructure.services.container import AppServices
from desktop_app.infrastructure.services.history import HistoryStore
from desktop_app.infrastructure.services.result_cache import ResultCache
from desktop_app.infrastructure.services.runtime import AsyncRuntime
from desktop_app.platform.macos.daemon import BackendApi, db_status
from desktop_app.platform.macos.ipc import protocol
from desktop_app.platform.macos.ipc.protocol import (
    Event,
    JsonObject,
    Request,
    encode_line,
)
from desktop_app.platform.macos.ipc.server import MAX_SOCKET_PATH_BYTES, IpcServer
from desktop_app.platform.macos.session import BackendSession
from desktop_app.platform import paths
from translate_logic.infrastructure.language_base import locations
from translate_logic.models import Example, FieldValue, TranslationResult

RESULT = TranslationResult(
    translation_ru=FieldValue.present("банк"),
    definitions_en=("A financial institution.",),
    examples=(Example("The bank is closed."), Example("He robbed a bank.")),
)


@dataclass(slots=True)
class _Translator:
    calls: list[str] = field(default_factory=lambda: [])

    def get_cached(
        self, text: str, source_lang: str, target_lang: str
    ) -> TranslationResult | None:
        del text, source_lang, target_lang
        return None

    def translate(
        self,
        text: str,
        lookup_text: str,
        source_lang: str,
        target_lang: str,
        on_partial: Callable[[TranslationResult], None] | None = None,
    ) -> Future[TranslationResult]:
        del lookup_text, source_lang, target_lang
        self.calls.append(text)
        if on_partial is not None:
            on_partial(TranslationResult(translation_ru=FieldValue.present("банк")))
        future: Future[TranslationResult] = Future()
        future.set_result(RESULT)
        return future

    def refresh_examples(
        self, lookup_text: str, *, limit: int
    ) -> Future[tuple[Example, ...]]:
        del lookup_text, limit
        future: Future[tuple[Example, ...]] = Future()
        future.set_result((Example("A river bank at dawn."),))
        return future


class _NoAnki:
    def __getattr__(self, name: str) -> object:
        raise AssertionError(f"anki must not be reached ({name})")


class _AnkiStatusProbe(_NoAnki):
    def __init__(self) -> None:
        self.calls = 0
        self.reply: Future[AnkiListResult] = Future()

    def model_names(self) -> Future[AnkiListResult]:
        self.calls += 1
        return self.reply


class _DeferredTranslator(_Translator):
    def __init__(self) -> None:
        super().__init__()
        self.jobs: dict[str, Future[TranslationResult]] = {}
        self.partials: dict[str, Callable[[TranslationResult], None]] = {}

    def translate(
        self,
        text: str,
        lookup_text: str,
        source_lang: str,
        target_lang: str,
        on_partial: Callable[[TranslationResult], None] | None = None,
    ) -> Future[TranslationResult]:
        del lookup_text, source_lang, target_lang
        self.calls.append(text)
        job = self.jobs.get(text)
        if job is None or job.done():
            job = Future()
            self.jobs[text] = job
            if on_partial is not None:
                self.partials[text] = on_partial
        return job


class _Anki:
    def __init__(self) -> None:
        self.started = asyncio.Event()
        self.first_reply: Future[AnkiAddResult] = Future()
        self.adds: list[tuple[str, str, str]] = []

    def find_deck_notes(
        self,
        deck: str,
        model: str,
        *,
        note_ids: tuple[int, ...] = (),
        expected_deck_id: int | None = None,
    ) -> Future[AnkiIdListResult]:
        del deck, model, note_ids, expected_deck_id
        result: Future[AnkiIdListResult] = Future()
        result.set_result(AnkiIdListResult(items=[], error=None, deck_id=1))
        return result

    def add_note(
        self,
        deck: str,
        model: str,
        fields: dict[str, str],
        *,
        expected_deck_id: int | None = None,
    ) -> Future[AnkiAddResult]:
        assert expected_deck_id == 1
        self.adds.append((deck, model, fields["Word"]))
        if len(self.adds) == 1:
            self.started.set()
            return self.first_reply
        result: Future[AnkiAddResult] = Future()
        result.set_result(AnkiAddResult(success=True, error=None, note_id=2))
        return result


@dataclass(slots=True)
class _Services:
    translation_flow: TranslationFlow
    anki_flow: AnkiFlow
    runtime: AsyncRuntime

    def cancel_active(self) -> None:
        return None


def _config() -> AppConfig:
    return AppConfig(
        languages=LanguageConfig(source="en", target="ru"),
        anki=AnkiConfig(deck="", model="", fields=AnkiFieldMap("", "", "", "", "")),
    )


def _socket_path() -> Path:
    directory = Path(tempfile.mkdtemp(prefix="tr-e2e-"))
    path = directory / "b.sock"
    if len(str(path).encode("utf-8")) > MAX_SOCKET_PATH_BYTES:
        pytest.skip("temporary directory too long for AF_UNIX sockets")
    return path


class _Client:
    def __init__(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        self._reader = reader
        self._writer = writer
        self._events: list[JsonObject] = []
        self._next = 1

    @property
    def events(self) -> list[JsonObject]:
        return self._events

    async def send(self, method: str, **params: object) -> int:
        request_id = self._next
        self._next += 1
        self._writer.write(
            encode_line(
                {"id": request_id, "method": method, "params": cast(JsonObject, params)}
            )
        )
        await self._writer.drain()
        return request_id

    async def call(self, method: str, **params: object) -> JsonObject:
        return await self.receive(await self.send(method, **params))

    async def _read(self) -> JsonObject:
        line = await asyncio.wait_for(self._reader.readline(), 10)
        assert line, "backend closed the connection"
        message = protocol.as_json_object(json.loads(line.decode("utf-8")))
        assert message is not None
        if "event" in message:
            self._events.append(message)
        return message

    async def receive(self, request_id: int) -> JsonObject:
        while True:
            message = await self._read()
            if "id" in message:
                assert message["id"] == request_id
                return message

    async def receive_final(self) -> JsonObject:
        while True:
            message = await self._read()
            if message.get("event") == Event.TRANSLATION_STATE:
                payload = protocol.as_json_object(message["payload"])
                assert payload is not None
                if payload["phase"] == protocol.Phase.FINAL:
                    return payload

    async def close(self) -> None:
        self._writer.close()
        await self._writer.wait_closed()

    def phases(self) -> list[str]:
        phases: list[str] = []
        for message in self._events:
            if message.get("event") != str(Event.TRANSLATION_STATE):
                continue
            payload = protocol.as_json_object(message.get("payload"))
            assert payload is not None
            phases.append(str(payload["phase"]))
        return phases


@asynccontextmanager
async def _serve(
    translator: TranslatorPort | None = None,
    anki: AnkiPort | None = None,
    config: AppConfig | None = None,
    *,
    daemon_dispatch: bool = False,
    runtime: AsyncRuntime | None = None,
) -> AsyncIterator[IpcServer]:
    socket_path = _socket_path()
    services = _Services(
        translation_flow=TranslationFlow(
            translator=translator if translator is not None else _Translator(),
            history=HistoryStore(),
        ),
        anki_flow=AnkiFlow(
            service=anki if anki is not None else cast(AnkiPort, _NoAnki())
        ),
        runtime=runtime if runtime is not None else AsyncRuntime(),
    )
    server_box: list[IpcServer] = []
    loop = asyncio.get_running_loop()

    def dispatch(callback: Callable[[], None]) -> None:
        loop.call_soon_threadsafe(callback)

    session = BackendSession(
        services=cast(AppServices, services),
        config=config if config is not None else _config(),
        dispatch=dispatch if daemon_dispatch else call_inline,
        emit=lambda event, payload: server_box[0].broadcast(event, payload),
        save_config=lambda config: None,
    )
    api = BackendApi(
        session=session,
        loop=loop,
        socket_path=socket_path,
        request_shutdown=lambda: None,
        engines=lambda: {"apple_dictionary": False, "apple_translation": False},
    )
    server = IpcServer(socket_path=socket_path, handler=api.handle, connect=api.connect)
    server_box.append(server)
    await server.start()
    try:
        yield server
    finally:
        await server.stop()
        socket_path.parent.rmdir()


@asynccontextmanager
async def _connect(
    server: IpcServer, *, window: bool = False
) -> AsyncIterator[_Client]:
    reader, writer = await asyncio.open_unix_connection(path=str(server.socket_path))
    client = _Client(reader, writer)
    try:
        if window:
            response = await client.call("ping", window_session=True)
            result = protocol.as_json_object(response["result"])
            assert result is not None
            assert result["capabilities"] == {
                "history_persistence": True,
                "window_session": True,
            }
        yield client
    finally:
        await client.close()


async def _run(scenario: Callable[[_Client], object]) -> None:
    async with _serve() as server, _connect(server) as client:
        result = scenario(client)
        if asyncio.iscoroutine(result):
            await result


def _translate_events(client: _Client) -> list[tuple[str, str]]:
    events: list[tuple[str, str]] = []
    for message in client.events:
        if message.get("event") == Event.TRANSLATION_STATE:
            payload = protocol.as_json_object(message.get("payload"))
            assert payload is not None
            state = protocol.as_json_object(payload.get("state"))
            assert state is not None
            events.append((str(payload["phase"]), str(state["original"])))
    return events


def test_window_handshake_can_translate_while_another_client_reads_database_status(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from threading import Event as ThreadEvent
    from desktop_app.platform.macos import daemon

    release = ThreadEvent()

    async def scenario() -> None:
        started = asyncio.Event()
        loop = asyncio.get_running_loop()

        def slow_status() -> JsonObject:
            loop.call_soon_threadsafe(started.set)
            assert release.wait(5)
            return {"definitions": True}

        monkeypatch.setattr(daemon, "db_status", slow_status)
        async with (
            _serve() as server,
            _connect(server) as status,
            _connect(server) as window,
        ):
            request = await status.send("ping")
            try:
                async with asyncio.timeout(1):
                    await started.wait()
                    response = await window.call(
                        "ping", window_session=True, identity_only=True
                    )
                    identity = protocol.as_json_object(response["result"])
                    assert identity is not None
                    assert identity["capabilities"] == {
                        "history_persistence": True,
                        "window_session": True,
                    }
                    assert "db" not in identity
                    assert (await window.call("translate", text="bank"))["ok"] is True
                    assert "final" in window.phases()
            finally:
                release.set()
            result = protocol.as_json_object((await status.receive(request))["result"])
            assert result is not None and result["db"] == {"definitions": True}

    asyncio.run(scenario())


def test_window_sessions_route_reverse_completions_and_history() -> None:
    async def scenario() -> None:
        translator = _DeferredTranslator()
        async with (
            _serve(translator) as server,
            _connect(server) as main,
            _connect(server, window=True) as first,
            _connect(server, window=True) as second,
        ):
            first_start = await first.call("translate", text="bank")
            second_start = await second.call("translate", text="went")
            assert first_start["id"] == second_start["id"]
            translator.jobs["went"].set_result(RESULT)
            second_copy = await second.call("copy_all")
            assert second_copy["ok"] is True
            assert _translate_events(second) == [("begin", "went"), ("final", "went")]
            assert (await first.call("copy_all"))["ok"] is False
            assert _translate_events(first) == [("begin", "bank")]

            translator.jobs["bank"].set_result(RESULT)
            # A preview already queued on another thread must not replace a final.
            translator.partials["bank"](
                TranslationResult(translation_ru=FieldValue.present("поздний ответ"))
            )
            first_copy = await first.call("copy_all")
            assert first_copy["ok"] is True
            assert _translate_events(first) == [("begin", "bank"), ("final", "bank")]
            history = await main.call("history.list")
            assert _translate_events(main) == []
            result = protocol.as_json_object(history["result"])
            assert result is not None
            items = result["items"]
            assert isinstance(items, list)
            assert [item["text"] for item in items if isinstance(item, dict)] == [
                "bank",
                "went",
            ]
            assert isinstance(items[1], dict)
            async with _connect(server, window=True) as restored:
                selected = await restored.call(
                    "history.select", entry_id=items[1]["entry_id"]
                )
                assert selected["ok"] is True
                assert _translate_events(restored) == [("final", "went")]
                assert _translate_events(first) == [
                    ("begin", "bank"),
                    ("final", "bank"),
                ]

    asyncio.run(scenario())


@pytest.mark.parametrize("word_text", ["look", "café", "résumé", "Å", "é"])
def test_capture_window_async_callbacks_are_isolated_by_socket_and_request(
    word_text: str,
) -> None:
    async def scenario() -> None:
        translator = _DeferredTranslator()
        phrase = "look\nэто up"
        async with (
            asyncio.timeout(5),
            _serve(translator, daemon_dispatch=True) as server,
            _connect(server) as main,
            _connect(server, window=True) as old,
            _connect(server, window=True) as word,
            _connect(server, window=True) as span,
        ):
            await old.call("translate", text="bank")
            await asyncio.to_thread(translator.jobs["bank"].set_result, RESULT)
            assert (await old.call("copy_all"))["ok"] is True

            word_reply, span_reply = await asyncio.gather(
                word.call("translate", text=word_text),
                span.call("translate", text=phrase),
            )
            assert word_reply["id"] == span_reply["id"]
            assert sorted(translator.calls) == sorted(["bank", word_text, phrase])
            word_job = translator.jobs[word_text]
            assert word_job.set_running_or_notify_cancel()
            assert _translate_events(word) == [("begin", word_text)]
            assert _translate_events(span) == [("begin", phrase)]

            for params in ({}, {"text": " \n "}, {"text": "это"}):
                invalid = await span.call("translate", **params)
                error = protocol.as_json_object(invalid["error"])
                assert error is not None and error["code"] == "invalid_params"
            assert sorted(translator.calls) == sorted(["bank", word_text, phrase])

            await asyncio.to_thread(translator.partials[phrase], RESULT)
            await asyncio.to_thread(translator.jobs[phrase].set_result, RESULT)
            assert (await span.call("copy_all"))["ok"] is True
            span_snapshot = protocol.as_json_object(span_reply["result"])
            assert span_snapshot is not None
            for event in span.events:
                if event["event"] != Event.TRANSLATION_STATE:
                    continue
                payload = protocol.as_json_object(event["payload"])
                assert payload is not None
                assert payload["request_id"] == span_snapshot["request_id"]
                state = protocol.as_json_object(payload["state"])
                assert state is not None and state["original_raw"] == phrase
            assert _translate_events(span) == [
                ("begin", phrase),
                ("partial", phrase),
                ("final", phrase),
            ]

            assert (await word.call("cancel"))["ok"] is True
            next_reply = await word.call("translate", text="look up")
            next_snapshot = protocol.as_json_object(next_reply["result"])
            word_snapshot = protocol.as_json_object(word_reply["result"])
            assert next_snapshot is not None and word_snapshot is not None
            assert next_snapshot["request_id"] != word_snapshot["request_id"]
            await asyncio.to_thread(translator.partials[word_text], RESULT)
            await asyncio.to_thread(word_job.set_result, RESULT)
            closed_job = translator.jobs["look up"]
            assert closed_job.set_running_or_notify_cancel()
            assert (await word.call("close"))["ok"] is True
            await asyncio.to_thread(translator.partials["look up"], RESULT)
            await asyncio.to_thread(closed_job.set_result, RESULT)
            assert (await word.call("close"))["ok"] is True
            assert _translate_events(word) == [
                ("begin", word_text),
                ("begin", "look up"),
            ]

            history = protocol.as_json_object(
                (await main.call("history.list"))["result"]
            )
            assert history is not None and isinstance(history["items"], list)
            assert [
                item["text"] for item in history["items"] if isinstance(item, dict)
            ] == [phrase, "bank"]
            assert _translate_events(main) == []
            assert (await old.call("copy_all"))["ok"] is True
            assert _translate_events(old) == [("begin", "bank"), ("final", "bank")]

    asyncio.run(scenario())


def test_buffered_history_request_burst_keeps_shared_connection() -> None:
    async def scenario() -> None:
        async with asyncio.timeout(5), _serve() as server, _connect(server) as main:
            # A burst of completed windows can ask the AppModel socket for history.
            # Put all frames on the socket before awaiting any of their responses.
            requests = [await main.send("history.list") for _ in range(24)]
            for request_id in requests:
                response = await main.receive(request_id)
                assert response == {
                    "id": request_id,
                    "ok": True,
                    "result": {"items": []},
                }
            assert (await main.call("ping"))["ok"] is True

    asyncio.run(scenario())


def test_windows_translate_while_shared_anki_status_is_pending() -> None:
    async def scenario() -> None:
        anki = _AnkiStatusProbe()
        runtime = AsyncRuntime()
        runtime.start()
        try:
            async with (
                asyncio.timeout(5),
                _serve(anki=cast(AnkiPort, anki), runtime=runtime) as server,
                _connect(server) as main,
            ):
                requests = [await main.send("anki.status") for _ in range(4)]
                history_request = await main.send("history.list")
                async with (
                    _connect(server, window=True) as word,
                    _connect(server, window=True) as phrase,
                ):
                    replies = await asyncio.gather(
                        word.call("translate", text="look"),
                        phrase.call("translate", text="look up"),
                    )
                    assert all(reply["ok"] is True for reply in replies)
                    assert _translate_events(word)[-1] == ("final", "look")
                    assert _translate_events(phrase)[-1] == ("final", "look up")
                    assert not anki.reply.done()
                    assert anki.calls == 1

                anki.reply.set_result(AnkiListResult(items=[], error="unavailable"))
                for request_id in requests:
                    status = protocol.as_json_object(
                        (await main.receive(request_id))["result"]
                    )
                    assert status is not None and status["available"] is False
                history = protocol.as_json_object(
                    (await main.receive(history_request))["result"]
                )
                assert history is not None and isinstance(history["items"], list)
                assert len(history["items"]) == 2
        finally:
            runtime.stop()

    asyncio.run(scenario())


def test_closing_one_window_preserves_a_shared_lookup_until_last_subscriber() -> None:
    async def scenario() -> None:
        translator = _DeferredTranslator()
        async with (
            _serve(translator) as server,
            _connect(server, window=True) as first,
            _connect(server, window=True) as second,
        ):
            await first.call("translate", text="bank")
            await second.call("translate", text="bank")
            assert (await first.call("close"))["ok"] is True
            assert not translator.jobs["bank"].done()
            translator.jobs["bank"].set_result(RESULT)
            assert (await second.call("copy_all"))["ok"] is True
            assert _translate_events(second) == [("begin", "bank"), ("final", "bank")]
            await second.call("translate", text="left")
            disconnected = translator.jobs["left"]
            await second.close()
            async with asyncio.timeout(2):
                while not disconnected.cancelled():
                    await asyncio.sleep(0.01)
            async with _connect(server, window=True) as reopened:
                await reopened.call("translate", text="left")
                assert translator.jobs["left"] is not disconnected
                translator.jobs["left"].set_result(RESULT)
                assert (await reopened.call("copy_all"))["ok"] is True
                assert _translate_events(reopened) == [
                    ("begin", "left"),
                    ("final", "left"),
                ]
                history = protocol.as_json_object(
                    (await reopened.call("history.list"))["result"]
                )
                assert history is not None and isinstance(history["items"], list)
                assert [
                    item["text"] for item in history["items"] if isinstance(item, dict)
                ] == ["left", "bank"]

    asyncio.run(scenario())


def test_shared_inflight_lookup_finishes_and_is_reused_from_real_result_cache(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def scenario() -> None:
        loop = asyncio.get_running_loop()
        runtime = AsyncRuntime()
        translator = translation_service.TranslationService(runtime, ResultCache())
        reply: Future[TranslationResult] = Future()
        provider_calls: asyncio.Queue[str] = asyncio.Queue()
        release_preview: Future[None] = Future()
        preview = TranslationResult(translation_ru=FieldValue.present("первый перевод"))

        async def receive_preview(client: _Client) -> None:
            async with asyncio.timeout(1):
                while "partial" not in client.phases():
                    await client._read()
            assert client.phases() == ["begin", "partial"]

        async def translate(
            text: str,
            _source_lang: str,
            _target_lang: str,
            *,
            on_partial: Callable[[TranslationResult], None],
            **_kwargs: object,
        ) -> TranslationResult:
            loop.call_soon_threadsafe(provider_calls.put_nowait, text)
            await asyncio.wrap_future(release_preview)
            on_partial(preview)
            return await asyncio.wrap_future(reply)

        monkeypatch.setattr(translation_service, "translate_async", translate)
        runtime.start()
        try:
            async with (
                asyncio.timeout(5),
                _serve(translator, daemon_dispatch=True) as server,
                _connect(server, window=True) as first,
                _connect(server, window=True) as second,
            ):
                await first.call("translate", text="café")
                assert await provider_calls.get() == "café"
                await second.call("translate", text="café")
                release_preview.set_result(None)
                await receive_preview(first)
                await receive_preview(second)
                async with _connect(server, window=True) as late:
                    await late.call("translate", text="café")
                    await receive_preview(late)
                await first.close()
                while server.client_count != 1:
                    await asyncio.sleep(0.01)
                assert not reply.done()
                reply.set_result(RESULT)
                final = protocol.as_json_object((await second.receive_final())["state"])
                assert final is not None and final["original_raw"] == "café"

                async with _connect(server, window=True) as cached:
                    cached_reply = protocol.as_json_object(
                        (await cached.call("translate", text="café"))["result"]
                    )
                    assert cached_reply is not None
                    cached_state = protocol.as_json_object(cached_reply["state"])
                    assert cached_state is not None
                    assert cached_state["encounter_id"] != final["encounter_id"]
                    assert {
                        k: v for k, v in cached_state.items() if k != "encounter_id"
                    } == {k: v for k, v in final.items() if k != "encounter_id"}
                    assert _translate_events(cached) == [("final", "café")]
                    assert provider_calls.empty()
                    history = protocol.as_json_object(
                        (await cached.call("history.list"))["result"]
                    )
                    assert history is not None and isinstance(history["items"], list)
                    assert len(history["items"]) == 1
        finally:
            await asyncio.wait_for(
                asyncio.wrap_future(
                    asyncio.run_coroutine_threadsafe(translator.close(), runtime.loop)
                ),
                timeout=2,
            )
            runtime.stop()

    asyncio.run(scenario())


@pytest.mark.parametrize("wait_for_timeout", [False, True])
def test_anki_apply_uses_each_prepared_origin_during_disconnect_or_timeout(
    monkeypatch: pytest.MonkeyPatch, wait_for_timeout: bool
) -> None:
    if wait_for_timeout:
        monkeypatch.setattr("desktop_app.platform.macos.daemon._ANKI_TIMEOUT_S", 0.15)

    async def scenario() -> None:
        anki = _Anki()
        config = AppConfig(
            languages=LanguageConfig(source="en", target="ru"),
            anki=AnkiConfig(
                deck="Default",
                model="Default",
                fields=AnkiFieldMap(
                    "Word", "Translation", "Example", "Definition", "Image"
                ),
            ),
        )
        async with (
            _serve(anki=cast(AnkiPort, anki), config=config) as server,
            _connect(server, window=True) as first,
            _connect(server, window=True) as second,
        ):
            await first.call("translate", text="bank")
            assert (
                await first.call("anki.prepare_upsert", deck="One", note_type="Type 1")
            )["ok"] is True
            await second.call("translate", text="went")
            assert (
                await second.call("anki.prepare_upsert", deck="Two", note_type="Type 2")
            )["ok"] is True
            decision = {"create_new": True}
            first_apply = await first.send("anki.apply_upsert", decision=decision)
            await asyncio.wait_for(anki.started.wait(), timeout=2)
            assert (await second.call("anki.apply_upsert", decision=decision))[
                "ok"
            ] is True
            if wait_for_timeout:
                timeout = await first.receive(first_apply)
                error = protocol.as_json_object(timeout["error"])
                assert error is not None and error["code"] == "timeout"
                retry = await first.call("anki.apply_upsert", decision=decision)
                assert retry["ok"] is False
            await first.close()
            async with asyncio.timeout(2):
                while server.client_count != 1:
                    await asyncio.sleep(0.01)
            assert not anki.first_reply.done()
            anki.first_reply.set_result(
                AnkiAddResult(success=True, error=None, note_id=1)
            )
            async with _connect(server, window=True) as reopened:
                assert (await reopened.call("anki.apply_upsert", decision=decision))[
                    "ok"
                ] is False
            assert anki.adds == [("One", "Type 1", "bank"), ("Two", "Type 2", "went")]

    asyncio.run(scenario())


def test_full_translate_flow_over_the_socket() -> None:
    async def scenario(client: _Client) -> None:
        ping = await client.call("ping")
        result = protocol.as_json_object(ping["result"])
        assert result is not None
        assert result["protocol"] == protocol.PROTOCOL_VERSION
        assert result["socket"].__class__ is str

        response = await client.call("translate", text="bank")
        assert response["ok"] is True
        body = protocol.as_json_object(response["result"])
        assert body is not None
        state = protocol.as_json_object(body["state"])
        assert state is not None
        assert state["translation_raw"] == "банк"
        assert state["loading"] is False
        assert state["can_add_anki"] is True
        assert state["examples"] == [
            {"en": "The bank is closed."},
            {"en": "He robbed a bank."},
        ]

        history = await client.call("history.list")
        items = protocol.as_json_object(history["result"])
        assert items is not None
        entries = items["items"]
        assert isinstance(entries, list) and len(entries) == 1
        entry = protocol.as_json_object(entries[0])
        assert entry is not None
        assert entry["text"] == "bank"
        assert entry["translation"] == "банк"

        copied = await client.call("copy_all")
        copy_body = protocol.as_json_object(copied["result"])
        assert copy_body is not None
        text = copy_body["text"]
        assert isinstance(text, str)
        assert text.splitlines()[0] == "Original: bank"

        refreshed = await client.call("examples.refresh")
        refresh_body = protocol.as_json_object(refreshed["result"])
        assert refresh_body is not None
        assert refresh_body["changed"] is True

        # begin + partial + final for translate, then two examples phases.
        assert client.phases()[:3] == ["begin", "partial", "final"]
        assert "examples" in client.phases()

    asyncio.run(_run(scenario))


def test_history_select_restores_a_previous_entry() -> None:
    async def scenario(client: _Client) -> None:
        await client.call("translate", text="bank")
        history = await client.call("history.list")
        body = protocol.as_json_object(history["result"])
        assert body is not None
        entries = body["items"]
        assert isinstance(entries, list)
        entry = protocol.as_json_object(entries[0])
        assert entry is not None
        entry_id = entry["entry_id"]

        selected = await client.call("history.select", entry_id=entry_id)
        assert selected["ok"] is True
        selected_body = protocol.as_json_object(selected["result"])
        assert selected_body is not None
        state = protocol.as_json_object(selected_body["state"])
        assert state is not None
        assert state["entry_id"] == entry_id
        assert state["translation_raw"] == "банк"

        missing = await client.call("history.select", entry_id=9999)
        assert missing["ok"] is False
        error = protocol.as_json_object(missing["error"])
        assert error is not None
        assert error["code"] == "no_active_entry"

    asyncio.run(_run(scenario))


def test_settings_roundtrip_and_error_shapes() -> None:
    async def scenario(client: _Client) -> None:
        settings = await client.call("settings.get")
        config = protocol.as_json_object(settings["result"])
        assert config is not None
        languages = protocol.as_json_object(config["languages"])
        assert languages == {"source": "en", "target": "ru"}

        unknown = await client.call("nope")
        assert unknown["ok"] is False
        error = protocol.as_json_object(unknown["error"])
        assert error is not None
        assert error["code"] == "unknown_method"

        bad = await client.call("translate")
        assert bad["ok"] is False
        bad_error = protocol.as_json_object(bad["error"])
        assert bad_error is not None
        assert bad_error["code"] == "invalid_params"

        no_entry = await client.call("copy_all")
        assert no_entry["ok"] is False
        no_entry_error = protocol.as_json_object(no_entry["error"])
        assert no_entry_error is not None
        assert no_entry_error["code"] == "no_active_entry"

    asyncio.run(_run(scenario))


def test_cancel_and_close_are_idempotent() -> None:
    async def scenario(client: _Client) -> None:
        await client.call("translate", text="bank")
        for method in ("cancel", "close", "cancel"):
            response = await client.call(method)
            assert response["ok"] is True
            assert protocol.as_json_object(response["result"]) == {}
        # History survives cancellation.
        history = await client.call("history.list")
        body = protocol.as_json_object(history["result"])
        assert body is not None
        assert isinstance(body["items"], list) and body["items"]

    asyncio.run(_run(scenario))


def test_db_status_reports_the_directory_the_bases_resolved_from(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    override = tmp_path / "db"
    override.mkdir()
    monkeypatch.setenv("TRANSLATOR_DB_DIR", str(override))
    monkeypatch.setattr(locations, "offline_base_dir_candidates", lambda: (override,))
    (override / "primary.sqlite3").write_bytes(b"x")

    status = db_status()

    assert status["primary"] is True
    assert status["fallback"] is False
    assert status["definitions"] is False
    assert status["dir"] == str(override)


def test_db_status_points_at_the_real_location_not_the_download_dir(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    # An override directory that is empty must not make the UI claim the bases
    # live there when they were actually found elsewhere.
    download_dir = tmp_path / "empty"
    real_dir = tmp_path / "real"
    download_dir.mkdir()
    real_dir.mkdir()
    (real_dir / "primary.sqlite3").write_bytes(b"x")
    monkeypatch.setattr(paths, "db_dir", lambda: download_dir)
    monkeypatch.setattr(
        locations, "offline_base_dir_candidates", lambda: (download_dir, real_dir)
    )
    # `resolve_offline_base_file` ends on `default_offline_base_dir()` for a
    # file no candidate holds; leaving that unpatched let the machine's own
    # store answer for `fallback` and the test measured the real disk.
    monkeypatch.setattr(locations, "default_offline_base_dir", lambda: download_dir)

    status = db_status()

    assert status["primary"] is True
    # `dir` is where a download would go; `sources` is where the file really is.
    assert status["dir"] == str(download_dir)
    sources = status["sources"]
    assert isinstance(sources, dict)
    assert sources["primary"] == str(real_dir)
    # A base that is absent reports no source rather than a plausible guess.
    assert sources["fallback"] is None
    assert status["fallback"] is False


def test_server_rejects_socket_paths_longer_than_af_unix_allows(tmp_path: Path) -> None:
    long_path = tmp_path / ("a" * 120) / "b.sock"

    async def scenario() -> None:
        server = IpcServer(socket_path=long_path, handler=_unused_handler)
        with pytest.raises(RuntimeError, match="AF_UNIX allows at most"):
            await server.start()

    asyncio.run(scenario())


async def _unused_handler(request: Request) -> JsonObject:
    raise AssertionError(f"handler must not run ({request.method})")


def test_second_backend_never_removes_the_running_socket() -> None:
    """A refused start must leave the live instance serving."""

    async def scenario() -> None:
        socket_path = _socket_path()

        async def handler(request: Request) -> JsonObject:
            return {"echo": request.method}

        first = IpcServer(socket_path=socket_path, handler=handler)
        await first.start()
        try:
            second = IpcServer(socket_path=socket_path, handler=handler)
            with pytest.raises(RuntimeError, match="already listening"):
                await second.start()
            # The losing instance still runs its shutdown path.
            await second.stop()

            assert socket_path.exists(), "the live socket was removed"
            reader, writer = await asyncio.open_unix_connection(path=str(socket_path))
            try:
                writer.write(encode_line({"id": 1, "method": "ping"}))
                await writer.drain()
                line = await asyncio.wait_for(reader.readline(), 5)
                message = protocol.as_json_object(json.loads(line.decode("utf-8")))
                assert message is not None and message["ok"] is True
            finally:
                writer.close()
        finally:
            await first.stop()
        assert not socket_path.exists()

    asyncio.run(scenario())
