from __future__ import annotations

import asyncio
from dataclasses import replace
import json
import threading
from urllib.parse import parse_qs, urlsplit

import pytest

from translate_logic.application.pipeline import translate as pipeline
from translate_logic.infrastructure.http.transport import AsyncFetcher
from translate_logic.infrastructure.providers import apple, cambridge
from translate_logic.infrastructure.providers.google import GoogleResult
from translate_logic.models import (
    LexicalEntry,
    LexicalInfo,
    LexicalSense,
    SourceToggles,
    TranslationResult,
)

_OFF = SourceToggles(False, False, False, False, False, False)
_ALL = replace(
    _OFF, google=True, cambridge=True, apple_dictionary=True, apple_translation=True
)
_GOOGLE = '{"sentences": [{"trans": "сберегательный банк"}]}'
_BILINGUAL = '<span class="trans" lang="ru">банк</span>'
_ENGLISH = '<div class="def ddef_d">a financial institution</div>'
_VALUES = {
    "google": "сберегательный банк",
    "bilingual": "банк",
    "dictionary": "берег",
    "machine": "кредитная организация",
}


class Providers:
    def __init__(self) -> None:
        names = (*_VALUES, "english")
        self.started = {name: asyncio.Event() for name in names}
        self.release = {name: asyncio.Event() for name in names}
        self.stopped = {name: asyncio.Event() for name in names}
        self.machine = _VALUES["machine"]
        self.bilingual = _BILINGUAL

    def patch(self, monkeypatch: pytest.MonkeyPatch) -> None:
        monkeypatch.setattr(apple, "is_available", lambda: True)
        monkeypatch.setattr(apple, "get_helper", lambda: self)

    async def hold(self, name: str) -> None:
        self.started[name].set()
        try:
            await self.release[name].wait()
        finally:
            self.stopped[name].set()

    async def fetch(self, url: str) -> str:
        parsed = urlsplit(url)
        if parsed.hostname == "translate.googleapis.com":
            await self.hold("google")
            return _GOOGLE
        assert parsed.hostname == "dictionary.cambridge.org"
        if parse_qs(parsed.query)["datasetsearch"] == ["english-russian"]:
            await self.hold("bilingual")
            return self.bilingual
        await self.hold("english")
        return _ENGLISH

    async def define(self, text: str, *, timeout: float) -> apple.AppleDefinition:
        assert text == "bank" and timeout == apple.DEFAULT_DEFINE_TIMEOUT_S
        await self.hold("dictionary")
        return apple.AppleDefinition(
            lexical=LexicalInfo(
                headword="bank",
                entries=(
                    LexicalEntry("noun", (LexicalSense(1, "", _VALUES["dictionary"]),)),
                ),
            ),
            dictionary="synthetic",
            raw="bank берег",
        )

    async def translate(
        self, text: str, *, source: str, target: str, timeout: float
    ) -> str:
        assert (text, source, target, timeout) == (
            "bank",
            "en",
            "ru",
            apple.DEFAULT_TRANSLATE_TIMEOUT_S,
        )
        await self.hold("machine")
        return self.machine


@pytest.mark.parametrize("first", list(_VALUES))
def test_ready_provider_publishes_once_before_peers_finish(
    monkeypatch: pytest.MonkeyPatch, first: str
) -> None:
    async def scenario() -> None:
        providers = Providers()
        providers.patch(monkeypatch)
        # A long primary wait makes the old Google head-of-line block observable.
        monkeypatch.setattr(pipeline, "_CAMBRIDGE_PRIMARY_WAIT_S", 1.0)
        results: list[TranslationResult] = []
        partial = asyncio.Event()

        def publish(result: TranslationResult) -> None:
            results.append(result)
            partial.set()

        task = asyncio.create_task(
            pipeline.translate_async(
                "bank", fetcher=providers.fetch, sources=_ALL, on_partial=publish
            )
        )
        try:
            async with asyncio.timeout(0.75):
                await asyncio.gather(
                    *(event.wait() for event in providers.started.values())
                )
                providers.release[first].set()
                await partial.wait()
                assert results[0].translation_ru.text == _VALUES[first]
                assert not task.done()
                for event in providers.release.values():
                    event.set()
                final = await task
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

        assert len(results) == 1
        assert set(final.translation_ru.text.split("; ")) == set(_VALUES.values())
        assert final.definitions_en == ("a financial institution",)
        assert final.lexical is not None and final.lexical.headword == "bank"

    asyncio.run(scenario())


@pytest.mark.parametrize(
    ("query", "sources", "enabled"),
    [
        ("bank", _ALL, ("google", "english", "bilingual", "dictionary", "machine")),
        (
            "bank",
            replace(_OFF, apple_dictionary=True, apple_translation=True),
            ("dictionary", "machine"),
        ),
        (
            "a",
            replace(_OFF, google=True, cambridge=True),
            ("google", "english", "bilingual"),
        ),
    ],
)
def test_parent_cancellation_drains_provider_children(
    monkeypatch: pytest.MonkeyPatch,
    query: str,
    sources: SourceToggles,
    enabled: tuple[str, ...],
) -> None:
    async def scenario() -> None:
        providers = Providers()
        providers.patch(monkeypatch)
        partials: list[TranslationResult] = []
        task = asyncio.create_task(
            pipeline.translate_async(
                query,
                fetcher=providers.fetch,
                sources=sources,
                on_partial=partials.append,
            )
        )
        async with asyncio.timeout(1):
            await asyncio.gather(*(providers.started[name].wait() for name in enabled))
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
            assert {
                name for name, stopped in providers.stopped.items() if stopped.is_set()
            } == set(enabled)
            assert partials == []

    asyncio.run(scenario())


def test_early_wrong_script_and_source_echo_do_not_claim_partial(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def scenario() -> None:
        providers = Providers()
        providers.patch(monkeypatch)
        providers.machine = "bank"
        providers.bilingual = '<span class="trans" lang="ru">banking</span>'
        partials: list[TranslationResult] = []
        task = asyncio.create_task(
            pipeline.translate_async(
                "bank",
                fetcher=providers.fetch,
                sources=_ALL,
                on_partial=partials.append,
            )
        )
        try:
            async with asyncio.timeout(1):
                await asyncio.gather(
                    *(event.wait() for event in providers.started.values())
                )
                for name in ("bilingual", "machine"):
                    providers.release[name].set()
                    await providers.stopped[name].wait()
                assert partials == []
                for event in providers.release.values():
                    event.set()
                await task
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        assert len(partials) == 1
        assert partials[0].translation_ru.text in (
            _VALUES["dictionary"],
            _VALUES["google"],
        )

    asyncio.run(scenario())


def test_mixed_source_echo_does_not_claim_partial(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def scenario() -> None:
        providers = Providers()
        text = "bank\nэто"
        google_finished = asyncio.Event()
        original_google = pipeline._run_google_with_budget
        partials: list[TranslationResult] = []

        async def fetch(url: str) -> str:
            if urlsplit(url).hostname == "translate.googleapis.com":
                return json.dumps({"sentences": [{"trans": text}]})
            return await providers.fetch(url)

        async def google(
            text: str, source: str, target: str, fetch: AsyncFetcher
        ) -> GoogleResult:
            result = await original_google(text, source, target, fetch)
            google_finished.set()
            return result

        monkeypatch.setattr(pipeline, "_run_google_with_budget", google)
        monkeypatch.setattr(pipeline, "_CAMBRIDGE_PRIMARY_WAIT_S", 1.0)
        task = asyncio.create_task(
            pipeline.translate_async(
                text,
                fetcher=fetch,
                sources=replace(_OFF, google=True, cambridge=True),
                on_partial=partials.append,
            )
        )
        try:
            async with asyncio.timeout(0.75):
                await google_finished.wait()
                assert partials == []
                providers.release["bilingual"].set()
                providers.release["english"].set()
                await task
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        assert [result.translation_ru.text for result in partials] == ["банк"]

    asyncio.run(scenario())


@pytest.mark.parametrize("cancel", [False, True])
def test_large_cambridge_pages_leave_loop_free_and_cancel_callbacks(
    monkeypatch: pytest.MonkeyPatch, cancel: bool
) -> None:
    async def scenario() -> None:
        loop = asyncio.get_running_loop()
        main_thread = threading.get_ident()
        ready: asyncio.Queue[tuple[str, int]] = asyncio.Queue()
        finished: asyncio.Queue[str] = asyncio.Queue()
        release = {"english": threading.Event(), "bilingual": threading.Event()}
        results: list[list[str]] = []
        partial = asyncio.Event()
        original_parse = cambridge.parse_cambridge_page

        async def fetch(url: str) -> str:
            is_bilingual = "datasetsearch=english-russian" in url
            sample = _BILINGUAL if is_bilingual else _ENGLISH
            return sample + '<span class="link">Related entry</span>' * 9000

        def parse(
            html: str, translation_lang: str | None = None
        ) -> cambridge.CambridgePageData:
            name = "bilingual" if translation_lang else "english"
            ident = threading.get_ident()
            loop.call_soon_threadsafe(ready.put_nowait, (name, ident))
            try:
                # Inline parsing fails by thread identity without blocking pytest.
                if ident != main_thread and not release[name].wait(2):
                    raise TimeoutError("parser test gate was not released")
                return original_parse(html, translation_lang)
            finally:
                loop.call_soon_threadsafe(finished.put_nowait, name)

        def publish(translations: list[str]) -> None:
            results.append(translations)
            partial.set()

        monkeypatch.setattr(cambridge, "parse_cambridge_page", parse)
        task = asyncio.create_task(
            cambridge.translate_cambridge("bank", fetch, on_bilingual=publish)
        )
        try:
            async with asyncio.timeout(1):
                threads = dict([await ready.get(), await ready.get()])
                assert threads.keys() == release.keys()
                assert main_thread not in threads.values()
                assert not task.done()
                if cancel:
                    task.cancel()
                    with pytest.raises(asyncio.CancelledError):
                        await task
                    for gate in release.values():
                        gate.set()
                    assert {
                        await finished.get(),
                        await finished.get(),
                    } == release.keys()
                    assert results == []
                else:
                    release["bilingual"].set()
                    await partial.wait()
                    assert results == [["банк"]]
                    assert not task.done()
                    release["english"].set()
                    final = await task
                    assert final.translations == ["банк"]
                    assert final.definitions_en == ["a financial institution"]
        finally:
            for gate in release.values():
                gate.set()
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    asyncio.run(scenario())
