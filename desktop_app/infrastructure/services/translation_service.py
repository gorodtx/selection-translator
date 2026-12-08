from __future__ import annotations

import asyncio
from collections.abc import Callable
from concurrent.futures import Future
from dataclasses import dataclass, field
import logging
import os
import threading
from typing import cast

import aiohttp

from desktop_app.infrastructure.services.result_cache import ResultCache
from desktop_app.infrastructure.services.runtime import AsyncRuntime
from translate_logic.infrastructure.http.cache import HttpCache
from translate_logic.application.pipeline.translate import (
    build_latency_fetcher,
    filter_examples,
    translate_async,
    warmup_pipeline_resources,
)
from translate_logic.infrastructure.http.transport import AsyncFetcher
from translate_logic.infrastructure.language_base.base import LanguageBase
from translate_logic.infrastructure.language_base.definitions_base import (
    DefinitionsBase,
)
from translate_logic.infrastructure.language_base.definitions_provider import (
    DefinitionsBaseProvider,
)
from translate_logic.infrastructure.language_base.multi_provider import (
    MultiLanguageBaseProvider,
)
from translate_logic.infrastructure.language_base.provider import (
    LanguageBaseProvider,
    default_fallback_language_base_path,
)
from translate_logic.models import (
    Example,
    SourceToggles,
    TranslationResult,
    TranslationStatus,
)
from translate_logic.shared.text import normalize_text


def _future_set() -> set[Future[object]]:
    return set()


type _PreviewCallback = Callable[[TranslationResult], None]


@dataclass(slots=True)
class _SharedLookup:
    future: Future[TranslationResult] = field(init=False)
    listeners: list[_PreviewCallback] = field(default_factory=list)
    preview: TranslationResult | None = None


def _notify_preview(listener: _PreviewCallback, result: TranslationResult) -> None:
    try:
        listener(result)
    except Exception:
        logging.getLogger(__name__).exception("Translation preview listener failed")


def _thread_lock() -> threading.Lock:
    return threading.Lock()


@dataclass(slots=True)
class TranslationService:
    runtime: AsyncRuntime
    result_cache: ResultCache
    sources: SourceToggles = SourceToggles()

    _session: aiohttp.ClientSession | None = None
    _fetcher: AsyncFetcher | None = None
    _session_lock: asyncio.Lock | None = None
    _http_cache: HttpCache = field(default_factory=HttpCache)
    _active: set[Future[object]] = field(default_factory=_future_set)
    _inflight: dict[str, _SharedLookup] = field(default_factory=dict)
    _state_lock: threading.Lock = field(default_factory=_thread_lock, repr=False)
    _generation: int = 0
    _language_base: LanguageBase = field(init=False)
    _definitions_base: DefinitionsBase = field(init=False)

    def __post_init__(self) -> None:
        self._language_base = MultiLanguageBaseProvider(
            primary=LanguageBaseProvider(),
            fallback=LanguageBaseProvider(
                db_path=default_fallback_language_base_path()
            ),
        )
        self._definitions_base = DefinitionsBaseProvider()

    def translate(
        self,
        text: str,
        lookup_text: str,
        source_lang: str,
        target_lang: str,
        on_partial: Callable[[TranslationResult], None] | None = None,
    ) -> Future[TranslationResult]:
        cache_key = _translation_key(text, source_lang, target_lang)
        replay: TranslationResult | None = None
        with self._state_lock:
            cached = self.result_cache.get(cache_key)
            if cached is not None:
                ready: Future[TranslationResult] = Future()
                ready.set_result(cached)
                return ready
            lookup = self._inflight.get(cache_key)
            new_lookup = False
            if lookup is None or lookup.future.done():
                new_lookup = True
                lookup = _SharedLookup()
                loop = self.runtime.loop
                lookup.future = asyncio.run_coroutine_threadsafe(
                    self._translate_async(
                        text,
                        lookup_text,
                        source_lang,
                        target_lang,
                        generation=self._generation,
                        cache_key=cache_key,
                        sources=self.sources,
                        lookup=lookup,
                    ),
                    loop,
                )
                self._inflight[cache_key] = lookup
                self._active.add(cast(Future[object], lookup.future))
            if on_partial is not None:
                replay = lookup.preview
                if replay is None:
                    lookup.listeners.append(on_partial)
            future = lookup.future

        if new_lookup:
            # add_done_callback may run inline for an already completed Future.
            def discard(done: Future[TranslationResult]) -> None:
                with self._state_lock:
                    self._active.discard(cast(Future[object], done))
                    current = self._inflight.get(cache_key)
                    if current is not None and current.future is done:
                        del self._inflight[cache_key]

            future.add_done_callback(discard)
        if on_partial is not None and replay is not None:
            _notify_preview(on_partial, replay)
        return future

    def get_cached(
        self, text: str, source_lang: str, target_lang: str
    ) -> TranslationResult | None:
        return self.result_cache.get(_translation_key(text, source_lang, target_lang))

    def refresh_examples(
        self,
        lookup_text: str,
        *,
        limit: int,
    ) -> Future[tuple[Example, ...]]:
        future = asyncio.run_coroutine_threadsafe(
            self._refresh_examples_async(lookup_text, limit=limit),
            self.runtime.loop,
        )
        self._register_future(cast(Future[object], future))
        return future

    def warmup(self) -> None:
        try:
            future = asyncio.run_coroutine_threadsafe(
                self._ensure_fetcher(), self.runtime.loop
            )
            future.add_done_callback(_drain_warmup_future)
            if _should_warmup_language_base():
                resources_future = asyncio.run_coroutine_threadsafe(
                    warmup_pipeline_resources(
                        language_base=(
                            self._language_base
                            if self.sources.offline_examples
                            else None
                        ),
                        definitions_base=(
                            self._definitions_base
                            if self.sources.definitions_pack
                            else None
                        ),
                    ),
                    self.runtime.loop,
                )
                resources_future.add_done_callback(_drain_warmup_future)
        except Exception:
            return

    def cancel_active(self) -> None:
        with self._state_lock:
            self._generation += 1
            active = list(self._active)
            self._active.clear()
            self._inflight.clear()
        for active_future in active:
            active_future.cancel()
        asyncio.run_coroutine_threadsafe(self._abort_session(), self.runtime.loop)

    async def _translate_async(
        self,
        text: str,
        lookup_text: str,
        source_lang: str,
        target_lang: str,
        *,
        generation: int,
        cache_key: str,
        lookup: _SharedLookup,
        sources: SourceToggles,
    ) -> TranslationResult:
        fetcher = await self._ensure_fetcher()

        def handle_partial(result: TranslationResult) -> None:
            if result.status is not TranslationStatus.SUCCESS:
                return
            with self._state_lock:
                if (
                    lookup.preview is not None
                    or generation != self._generation
                    or lookup.future.cancelled()
                ):
                    return
                lookup.preview = result
                listeners, lookup.listeners = lookup.listeners, []
            for listener in listeners:
                _notify_preview(listener, result)

        result = await translate_async(
            text,
            source_lang,
            target_lang,
            lookup_text=lookup_text,
            fetcher=fetcher,
            language_base=self._language_base if sources.offline_examples else None,
            definitions_base=(
                self._definitions_base if sources.definitions_pack else None
            ),
            on_partial=handle_partial,
            sources=sources,
        )
        with self._state_lock:
            if generation != self._generation or lookup.future.cancelled():
                raise asyncio.CancelledError()
            if (
                result.status is TranslationStatus.SUCCESS
                and self._inflight.get(cache_key) is lookup
            ):
                self.result_cache.set(cache_key, result)
        return result

    def update_sources(self, sources: SourceToggles) -> None:
        """Existing windows can finish with the sources they requested."""
        with self._state_lock:
            if sources != self.sources:
                self.sources = sources
                self._inflight.clear()
                self.result_cache.clear()

    async def _refresh_examples_async(
        self,
        lookup_text: str,
        *,
        limit: int,
    ) -> tuple[Example, ...]:
        normalized = normalize_text(lookup_text)
        if (
            not normalized
            or limit <= 0
            or not self.sources.offline_examples
            or not self._language_base.is_available
        ):
            return ()
        loop = asyncio.get_running_loop()
        examples = await loop.run_in_executor(
            None,
            lambda: self._language_base.get_examples(word=normalized, limit=limit),
        )
        return tuple(filter_examples(list(examples)))

    async def _ensure_fetcher(self) -> AsyncFetcher:
        if self._fetcher is not None and self._session is not None:
            return self._fetcher
        lock = self._session_lock
        if lock is None:
            lock = asyncio.Lock()
            self._session_lock = lock
        async with lock:
            if self._fetcher is not None and self._session is not None:
                return self._fetcher
            self._session = aiohttp.ClientSession()
            self._fetcher = build_latency_fetcher(
                self._session,
                cache=self._http_cache,
            )
            return self._fetcher

    async def close(self) -> None:
        await self._abort_session()

    def _register_future(self, future: Future[object]) -> None:
        with self._state_lock:
            self._active.add(future)

        def _discard(done: Future[object]) -> None:
            del done
            with self._state_lock:
                self._active.discard(future)

        future.add_done_callback(_discard)

    async def _abort_session(self) -> None:
        session = self._session
        self._session = None
        self._fetcher = None
        if session is None:
            return
        await session.close()


def _drain_warmup_future[T](future: Future[T]) -> None:
    # Swallow the result so a cancelled warmup does not surface as an
    # unhandled exception in the callback (noisy under launchd).
    try:
        future.exception()
    except Exception:
        return


def _cache_key(text: str, source_lang: str, target_lang: str) -> str:
    normalized = normalize_text(text)
    return f"{source_lang}:{target_lang}:{normalized}"


def _translation_key(text: str, source_lang: str, target_lang: str) -> str:
    return _cache_key(text, source_lang, target_lang)


def _should_warmup_language_base() -> bool:
    value = os.environ.get("TRANSLATOR_WARMUP_LANGUAGE_BASE_ON_START", "1")
    normalized = value.strip().lower()
    return normalized not in {"0", "false", "no", "off"}
