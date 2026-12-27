"""Headless macOS backend: shared services + session behind the UDS protocol.

Run with ``python -m desktop_app.platform.macos.daemon``. The SwiftUI shell
connects to :func:`desktop_app.platform.paths.socket_path`.
"""

from __future__ import annotations

import argparse
import asyncio
from base64 import b64encode
from collections.abc import Awaitable, Callable
import concurrent.futures
import contextlib
import logging
from logging.handlers import RotatingFileHandler
import os
from pathlib import Path
import signal
import sys
from typing import Final

from desktop_app.application.anki_status import AnkiActionResult
from translate_logic.models import SourceToggles
from translate_logic.associations import AssociationEngine
from desktop_app.application.use_cases.anki_upsert import AnkiUpsertPreview
from desktop_app.config import AppConfig, load_config, save_config
from desktop_app.infrastructure.services.container import AppServices
from desktop_app.infrastructure.services.history_persistence import HistoryPersistence
from desktop_app.platform import paths
from desktop_app.platform.macos.ipc.protocol import (
    PROTOCOL_VERSION,
    ErrorCode,
    Event,
    JsonObject,
    Method,
    ProtocolDecodeError,
    Request,
    action_result_to_json,
    anki_decision_from_json,
    anki_preview_to_json,
    anki_status_to_json,
    config_from_json,
    config_to_json,
    db_progress_to_json,
    deck_list_to_json,
    field_list_to_json,
    get_int,
    get_object,
    get_str,
    history_item_to_json,
    model_list_to_json,
    view_state_to_json,
)
from desktop_app.platform.macos.db_download import (
    DatabaseDownloader,
    LockError,
    Progress,
    load_assets,
    resolve_lock_path,
)
from desktop_app.platform.macos.ipc.server import (
    IpcConnection,
    IpcServer,
    RequestHandler,
)
from desktop_app.platform.macos.session import (
    BackendSession,
    SessionError,
    StateSnapshot,
    UpsertOutcome,
)
from translate_logic.infrastructure.language_base.locations import (
    resolve_offline_base_file,
)
from translate_logic.infrastructure.providers import apple

BACKEND_VERSION: Final[str] = "0.3.0"
_ANKI_TIMEOUT_S: Final[float] = 20.0
_EXAMPLES_TIMEOUT_S: Final[float] = 15.0
_SETTINGS_TIMEOUT_S: Final[float] = 5.0
_DB_FILES: Final[dict[str, str]] = {
    "primary": "primary.sqlite3",
    "fallback": "fallback.sqlite3",
    "definitions": "definitions_pack.sqlite3",
}

logger = logging.getLogger(__name__)


def engine_status(sources: SourceToggles | None = None) -> JsonObject:
    """Availability and consent are different answers.

    Onboarding must not show a source the user switched off as if it were
    broken, so each engine reports whether it is installed *and* whether it is
    allowed.
    """
    status = apple.engine_status()
    toggles = sources or SourceToggles()
    status["enabled"] = {
        "apple_dictionary": toggles.apple_dictionary,
        "apple_translation": toggles.apple_translation,
        "google": toggles.google,
        "cambridge": toggles.cambridge,
        "offline_examples": toggles.offline_examples,
        "definitions_pack": toggles.definitions_pack,
    }
    return status


def db_status() -> JsonObject:
    """Report which offline bases are reachable, and where each one really is.

    Reporting only a single directory alongside three booleans could lie in
    both directions: name the download directory while the files were read
    from a repo checkout, or name an override that is empty while answering
    "present". Each base now carries the directory it resolved from, so the
    client can tell "present" from "present, but not where you think".
    ``dir`` stays the directory a download would go to.
    """
    status: JsonObject = {}
    sources: JsonObject = {}
    for key, name in _DB_FILES.items():
        path = resolve_offline_base_file(name)
        exists = path.exists()
        status[key] = exists
        sources[key] = str(path.parent) if exists else None
    status["dir"] = str(paths.db_dir())
    status["sources"] = sources
    status["pending_bytes"] = _pending_download_bytes(status)
    return status


def _pending_download_bytes(status: JsonObject) -> int | None:
    """How much a download would pull, so onboarding can say so beforehand.

    The bases are 1.8 GB. A button that starts that without saying what it
    costs is the kind of surprise people meter their connection over. Presence
    is the only signal used here — verifying digests would hash 1.8 GB on every
    ping, and a present-but-corrupt file is the downloader's business anyway.

    None means the lock could not be read, which is not the same as nothing to
    download: the client must not render it as "ready".
    """
    try:
        assets = load_assets(resolve_lock_path())
    except LockError:
        return None
    missing = {name for key, name in _DB_FILES.items() if status.get(key) is not True}
    total = 0
    for asset in assets:
        if asset.name in missing:
            if asset.size <= 0:
                return None
            total += asset.size
    return total


class BackendApi:
    def __init__(
        self,
        *,
        session: BackendSession,
        loop: asyncio.AbstractEventLoop,
        socket_path: Path,
        request_shutdown: Callable[[], None],
        engines: Callable[[], JsonObject] | None = None,
        refresh_engines: Callable[[], None] | None = None,
        refresh_engines_async: Callable[[], Awaitable[None]] | None = None,
        downloader: DatabaseDownloader | None = None,
    ) -> None:
        self._session = session
        self._loop = loop
        self._socket_path = socket_path
        self._request_shutdown = request_shutdown
        self._engines = engines or (lambda: engine_status(self._session.config.sources))
        self._refresh_engines = refresh_engines
        self._refresh_engines_async = refresh_engines_async
        self._downloader = downloader
        self.associations = AssociationEngine()

    def connect(self, peer: IpcConnection) -> tuple[RequestHandler, Callable[[], None]]:
        """Opt a Swift window into state and events owned by this socket."""
        window: BackendSession | None = None

        def close() -> None:
            nonlocal window
            if window is not None:
                window.cancel()
                window = None

        async def handle(request: Request) -> JsonObject:
            nonlocal window
            if (
                request.method == Method.PING
                and request.params.get("window_session") is True
            ):
                if window is None:
                    peer.receives_broadcast = False
                    window = self._session.for_window(peer.emit)
                return await self._ping(
                    identity_only=request.params.get("identity_only") is True,
                    window_session=True,
                )
            if peer.receives_broadcast:
                return await self.handle(request)
            if request.method == Method.CLOSE:
                close()
                return {}
            if window is None:
                raise ProtocolDecodeError(
                    ErrorCode.NO_ACTIVE_ENTRY, "Window is closed."
                )
            window.use_config(self._session.config)
            return await self.handle(request, window=window)

        return handle, close

    async def handle(
        self, request: Request, *, window: BackendSession | None = None
    ) -> JsonObject:
        try:
            method = Method(request.method)
        except ValueError as exc:
            raise ProtocolDecodeError(
                ErrorCode.UNKNOWN_METHOD, f"Unknown method {request.method!r}."
            ) from exc
        try:
            return await self._dispatch(method, request.params, window=window)
        except SessionError as exc:
            raise ProtocolDecodeError(exc.code, exc.message) from exc
        except TimeoutError as exc:
            code = (
                ErrorCode.TIMEOUT
                if method is Method.ANKI_APPLY_UPSERT
                else ErrorCode.INTERNAL
            )
            raise ProtocolDecodeError(code, f"{method} timed out.") from exc

    async def _dispatch(
        self,
        method: Method,
        params: JsonObject,
        *,
        window: BackendSession | None = None,
    ) -> JsonObject:
        session = (
            window
            if window is not None
            and method
            in {
                Method.TRANSLATE,
                Method.HISTORY_SELECT,
                Method.EXAMPLES_REFRESH,
                Method.COPY_ALL,
                Method.CANCEL,
                Method.ANKI_PREPARE_UPSERT,
                Method.ANKI_APPLY_UPSERT,
            }
            else self._session
        )
        if method is Method.PING:
            return await self._ping(identity_only=params.get("identity_only") is True)
        if method in {
            Method.ASSOCIATIONS_SUGGEST,
            Method.ASSOCIATIONS_IMAGES,
            Method.ASSOCIATIONS_MEDIA,
        }:
            return await self._association(method, params)
        if method is Method.TRANSLATE:
            return _snapshot_json(session.translate(get_str(params, "text")))
        if method is Method.CANCEL or method is Method.CLOSE:
            session.cancel()
            return {}
        if method is Method.HISTORY_LIST:
            return {"items": [history_item_to_json(item) for item in session.history()]}
        if method is Method.HISTORY_SELECT:
            return _snapshot_json(session.select_history(get_int(params, "entry_id")))
        if method is Method.EXAMPLES_REFRESH:

            def start_refresh(
                reply: Callable[[tuple[StateSnapshot, bool]], None],
            ) -> None:
                session.refresh_examples(lambda snap, flag: reply((snap, flag)))

            snapshot, changed = await self._await_reply(
                start_refresh, _EXAMPLES_TIMEOUT_S
            )
            payload = _snapshot_json(snapshot)
            payload["changed"] = changed
            return payload
        if method is Method.COPY_ALL:
            return {"text": session.copy_all_text()}
        if method is Method.ANKI_STATUS:
            status = await self._await_reply(session.anki_status, _ANKI_TIMEOUT_S)
            return anki_status_to_json(status, available=session.anki_available)
        if method is Method.ANKI_DECKS:
            decks = await self._await_reply(session.anki_decks, _ANKI_TIMEOUT_S)
            return deck_list_to_json(decks)
        if method is Method.ANKI_MODEL_FIELDS:
            fields = await self._await_reply(session.anki_model_fields, _ANKI_TIMEOUT_S)
            return field_list_to_json(fields)
        if method is Method.ANKI_MODEL_NAMES:
            names = await self._await_reply(session.anki_model_names, _ANKI_TIMEOUT_S)
            return model_list_to_json(names)
        if method is Method.ANKI_SELECT_DECK:
            deck = get_str(params, "deck")

            def start_select(reply: Callable[[AnkiActionResult], None]) -> None:
                session.anki_select_deck(deck, reply)

            result = await self._await_reply(start_select, _ANKI_TIMEOUT_S)
            return action_result_to_json(result)
        if method is Method.ANKI_CREATE_MODEL:
            result = await self._await_reply(session.anki_create_model, _ANKI_TIMEOUT_S)
            return action_result_to_json(result)
        if method is Method.ANKI_CREATE_MEMORY_MODEL:
            await asyncio.wait_for(session.anki_create_memory_model(), _ANKI_TIMEOUT_S)
            return {"model": "Translator Memory"}
        if method is Method.ANKI_PREPARE_UPSERT:
            draft_deck = get_str(params, "deck") if "deck" in params else None
            note_type = get_str(params, "note_type") if "note_type" in params else None

            def start_prepare(
                reply: Callable[[tuple[AnkiUpsertPreview | None, str | None]], None],
            ) -> None:
                session.anki_prepare_upsert(
                    lambda prev, err: reply((prev, err)),
                    deck=draft_deck,
                    note_type=note_type,
                )

            preview, error = await self._await_reply(start_prepare, _ANKI_TIMEOUT_S)
            if preview is None:
                raise ProtocolDecodeError(
                    ErrorCode.ANKI, error or "Failed to prepare upsert."
                )
            return {"preview": anki_preview_to_json(preview)}
        if method is Method.ANKI_APPLY_UPSERT:
            decision = anki_decision_from_json(get_object(params, "decision"))

            def start_apply(reply: Callable[[UpsertOutcome], None]) -> None:
                session.anki_apply_upsert(decision, reply)

            outcome = await self._await_reply(start_apply, _ANKI_TIMEOUT_S)
            return {"outcome": outcome.outcome, "message": outcome.message}
        if method is Method.ENGINES_REFRESH:
            # `ping` refreshes a stale status in the background, so the answer
            # it returns is still the old one. After the app downloads the
            # language pair it needs the new value now, or onboarding keeps
            # offering a download for a pair that is already installed.
            if self._refresh_engines_async is not None:
                await self._refresh_engines_async()
            return self._engines()
        if method is Method.DB_DOWNLOAD:
            if self._downloader is None:
                raise ProtocolDecodeError(
                    ErrorCode.NOT_READY, "downloads are not available here"
                )
            try:
                pending = await self._downloader.start()
            except LockError as exc:
                raise ProtocolDecodeError(ErrorCode.INTERNAL, str(exc)) from exc
            return {"started": self._downloader.is_running, "files": list(pending)}
        if method is Method.DB_CANCEL:
            cancelled = (
                self._downloader.cancel() if self._downloader is not None else False
            )
            return {"cancelled": cancelled}
        if method is Method.SETTINGS_GET:
            return config_to_json(session.config)
        if method is Method.SETTINGS_SAVE:
            config = config_from_json(get_object(params, "config"))

            def start_save(reply: Callable[[AnkiActionResult], None]) -> None:
                session.save_settings(config, reply)

            result = await self._await_reply(start_save, _SETTINGS_TIMEOUT_S)
            return action_result_to_json(result)
        if method is Method.SHUTDOWN:
            self._loop.call_soon(self._request_shutdown)
            return {}
        raise ProtocolDecodeError(ErrorCode.UNKNOWN_METHOD, f"Unhandled {method}.")

    async def _association(self, method: Method, params: JsonObject) -> JsonObject:
        try:
            if method is Method.ASSOCIATIONS_SUGGEST:
                suggestions = await self.associations.suggest(
                    get_str(params, "word"),
                    get_str(params, "meaning", required=False),
                    get_str(params, "pos", required=False),
                )
                return {
                    "synonyms": list(suggestions["synonyms"]),
                    "related": list(suggestions["related"]),
                    "sounds": list(suggestions["sounds"]),
                    "actions": list(suggestions["actions"]),
                }
            if method is Method.ASSOCIATIONS_IMAGES:
                page = await self.associations.images(
                    get_str(params, "query"),
                    get_str(params, "kind") if "kind" in params else "object",
                    get_int(params, "page") if "page" in params else 1,
                )
                return {
                    "items": [
                        {
                            "id": item["id"],
                            "title": item["title"],
                            "source": item["source"],
                            "license": item["license"],
                            "author": item["author"],
                        }
                        for item in page["items"]
                    ],
                    "more": page["more"],
                }
            thumbnail = params.get("thumbnail", False)
            offset = get_int(params, "offset") if "offset" in params else 0
            if not isinstance(thumbnail, bool) or offset < 0:
                raise ValueError("Invalid media request")
            data, mime = await self.associations.media(
                get_str(params, "media_id"), thumbnail
            )
            if offset >= len(data):
                raise ValueError("Invalid media offset")
            # Keep each base64 frame well below the existing one-MiB NDJSON limit.
            end = min(offset + 512 * 1024, len(data))
            return {
                "data": b64encode(data[offset:end]).decode("ascii"),
                "mime": mime,
                "more": end < len(data),
            }
        except KeyError as exc:
            raise ProtocolDecodeError(
                ErrorCode.NOT_READY, "Image expired. Search again."
            ) from exc
        except ValueError as exc:
            raise ProtocolDecodeError(
                ErrorCode.INVALID_PARAMS, "Invalid image or search."
            ) from exc
        except OSError as exc:
            raise ProtocolDecodeError(
                ErrorCode.NOT_READY, "Images unavailable. Try again or choose a file."
            ) from exc

    async def _fresher_engines(self, engines: JsonObject) -> JsonObject:
        """A stale snapshot is either aged or absent, and they differ.

        Aged is answered from cache and refreshed behind the reply: `ping` runs
        on every connect and must stay fast. Absent means the startup probe is
        still in flight, and `unknown` would reach the shell as "no Apple
        engines" — the onboarding stages cannot tell that from a real absence,
        so it is worth waiting for the real answer instead.
        """
        never_probed = engines.get("translation_status") == "unknown"
        if never_probed and self._refresh_engines_async is not None:
            await self._refresh_engines_async()
            return self._engines()
        if self._refresh_engines is not None:
            self._refresh_engines()
        return engines

    async def _ping(
        self, *, identity_only: bool, window_session: bool = False
    ) -> JsonObject:
        capabilities: JsonObject = {"history_persistence": True}
        if window_session:
            capabilities["window_session"] = True
        reply: JsonObject = {
            "version": BACKEND_VERSION,
            "protocol": PROTOCOL_VERSION,
            "capabilities": capabilities,
            "pid": os.getpid(),
            "platform": sys.platform,
            "socket": str(self._socket_path),
        }
        # The transport validates identity before it sends its first request.
        # Only a full status request needs filesystem and on-device engine probes.
        if not identity_only:
            engines = self._engines()
            if engines.get("stale") is True:
                engines = await self._fresher_engines(engines)
            reply["engines"] = engines
            reply["db"] = await asyncio.to_thread(db_status)
        return reply

    async def _await_reply[T](
        self,
        start: Callable[[Callable[[T], None]], None],
        timeout: float,
    ) -> T:
        future: asyncio.Future[T] = self._loop.create_future()

        def _reply(value: T) -> None:
            if not future.done():
                future.set_result(value)

        start(_reply)
        return await asyncio.wait_for(future, timeout)


def _snapshot_json(snapshot: StateSnapshot) -> JsonObject:
    return {
        "request_id": snapshot.request_id,
        "state": view_state_to_json(
            snapshot.state,
            entry_id=snapshot.entry_id,
            lexical=snapshot.lexical,
            translation_raw=snapshot.translation_raw,
            encounter_id=snapshot.encounter_id,
        ),
    }


class Daemon:
    def __init__(self, *, socket_path: Path) -> None:
        self._socket_path = socket_path
        self._stop_event: asyncio.Event | None = None

    def request_stop(self) -> None:
        if self._stop_event is not None:
            self._stop_event.set()

    async def run(self) -> None:
        loop = asyncio.get_running_loop()
        self._stop_event = asyncio.Event()
        config: AppConfig = load_config()
        services = AppServices.create(sources=config.sources)
        history = HistoryPersistence(
            services.history, paths.config_dir() / "history.json"
        )
        await history.start()
        services.start()

        def dispatch(callback: Callable[[], None]) -> None:
            loop.call_soon_threadsafe(callback)

        server: IpcServer | None = None

        def emit(event: Event, payload: JsonObject) -> None:
            if server is not None:
                server.broadcast(event, payload)

        pid_path: Path | None = None
        session = BackendSession(
            services=services,
            config=config,
            dispatch=dispatch,
            emit=emit,
            save_config=save_config,
        )

        def refresh_engines() -> None:
            future = asyncio.run_coroutine_threadsafe(
                apple.refresh_status(), services.runtime.loop
            )
            future.add_done_callback(_log_engine_refresh)

        def on_progress(progress: Progress) -> None:
            emit(
                Event.DB_PROGRESS,
                db_progress_to_json(
                    file=progress.file,
                    state=str(progress.state),
                    received=progress.received,
                    total=progress.total,
                    error=progress.error,
                ),
            )

        downloader = DatabaseDownloader(
            lock_path=resolve_lock_path(),
            target_dir=paths.db_dir(),
            emit=on_progress,
        )

        async def refresh_engines_now() -> None:
            future = asyncio.run_coroutine_threadsafe(
                apple.refresh_status(), services.runtime.loop
            )
            with contextlib.suppress(Exception):
                await asyncio.wait_for(asyncio.wrap_future(future), 5.0)

        api = BackendApi(
            session=session,
            loop=loop,
            socket_path=self._socket_path,
            request_shutdown=self.request_stop,
            refresh_engines=refresh_engines,
            refresh_engines_async=refresh_engines_now,
            downloader=downloader,
        )
        if apple.is_available():
            refresh_engines()
        server = IpcServer(
            socket_path=self._socket_path, handler=api.handle, connect=api.connect
        )
        for signum in (signal.SIGINT, signal.SIGTERM):
            with contextlib.suppress(NotImplementedError, RuntimeError):
                loop.add_signal_handler(signum, self.request_stop)
        try:
            await server.start()
            pid_path = await asyncio.to_thread(_write_pid_file, self._socket_path)
            logger.info("backend %s ready (pid %d)", BACKEND_VERSION, os.getpid())
            parent_pid = _configured_parent_pid()
            parent_watch = (
                asyncio.create_task(_monitor_parent(parent_pid, self.request_stop))
                if parent_pid is not None
                else None
            )
            try:
                await self._stop_event.wait()
            finally:
                if parent_watch is not None:
                    parent_watch.cancel()
                    with contextlib.suppress(asyncio.CancelledError):
                        await parent_watch
        finally:
            logger.info("backend shutting down")
            await server.stop()
            await api.associations.close()
            downloader.cancel()
            await downloader.wait()
            session.cancel()
            await history.close()
            await _close_services(services)
            with contextlib.suppress(OSError):
                if pid_path is not None and pid_path.exists():
                    pid_path.unlink()


def _configured_parent_pid() -> int | None:
    raw = os.environ.get("TRANSLATOR_PARENT_PID", "").strip()
    if not raw:
        return None
    try:
        pid = int(raw)
        if pid > 1:
            return pid
    except ValueError:
        pass
    logger.warning("Ignoring invalid backend parent PID")
    return None


async def _monitor_parent(
    expected_pid: int, request_stop: Callable[[], None], *, interval: float = 0.5
) -> None:
    """Opt-in child ownership: shutdown ourselves if our app parent disappears.

    Compare actual parent identity instead of probing/signalling an arbitrary
    PID. Launchd/external daemons have no opt-in and keep their existing life.
    A parent that already died during startup also triggers a clean shutdown.
    """
    while os.getppid() == expected_pid:
        await asyncio.sleep(interval)
    logger.info("owning app exited; backend shutting down")
    request_stop()


def _log_engine_refresh(
    future: concurrent.futures.Future[apple.AppleEngineStatus | None],
) -> None:
    try:
        status = future.result()
    except concurrent.futures.CancelledError:
        # Shutdown raced the probe; nothing to report.
        return
    except Exception:
        logger.exception("apple engine status refresh failed")
        return
    if status is None:
        logger.info("apple engines unavailable")
        return
    logger.info(
        "apple engines: dictionaries=%s translation=%s",
        list(status.dictionaries),
        status.translation_status,
    )


async def _close_services(services: AppServices) -> None:
    # AppServices.stop() cancels the close futures if they are not done yet;
    # give aiohttp sessions a moment to close cleanly before tearing down.
    for coroutine in (services.translator.close(), services.anki.close()):
        future = asyncio.run_coroutine_threadsafe(coroutine, services.runtime.loop)
        with contextlib.suppress(Exception):
            await asyncio.wait_for(asyncio.wrap_future(future), 2.0)
    services.stop()


def _write_pid_file(socket_path: Path) -> Path | None:
    pid_path = socket_path.with_suffix(".pid")
    try:
        pid_path.parent.mkdir(parents=True, exist_ok=True)
        pid_path.write_text(str(os.getpid()), encoding="utf-8")
    except OSError:
        return None
    return pid_path


def _configure_logging(level: str) -> None:
    root = logging.getLogger()
    root.setLevel(getattr(logging, level.upper(), logging.INFO))
    formatter = logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s")
    stream = logging.StreamHandler(sys.stderr)
    stream.setFormatter(formatter)
    root.addHandler(stream)
    try:
        log_dir = paths.log_dir()
        log_dir.mkdir(parents=True, exist_ok=True)
        file_handler = RotatingFileHandler(
            log_dir / "backend.log", maxBytes=2_000_000, backupCount=3
        )
        file_handler.setFormatter(formatter)
        root.addHandler(file_handler)
    except OSError:
        logger.warning("file logging disabled: cannot create log dir")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Translator macOS backend daemon")
    parser.add_argument(
        "--socket", type=Path, default=None, help="socket path override"
    )
    parser.add_argument("--log-level", default="INFO")
    args = parser.parse_args(argv)
    _configure_logging(str(args.log_level))
    socket_path: Path = args.socket if args.socket is not None else paths.socket_path()
    daemon = Daemon(socket_path=socket_path)
    try:
        asyncio.run(daemon.run())
    except KeyboardInterrupt:
        return 0
    except RuntimeError as exc:
        logger.error("%s", exc)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
