"""Fetch the offline bases from inside the app.

Settings invokes the daemon when the shared database store needs setup.
URLs and digests come from
``scripts/db-bundle.lock.json``, every file is verified before it is moved into
place, and a file that already matches its digest is not fetched again.
"""

from __future__ import annotations

import asyncio
from collections.abc import Callable, Sequence
from contextlib import suppress
from dataclasses import dataclass, field
from enum import StrEnum
import errno
import hashlib
import json
import logging
from os import stat_result
from pathlib import Path
from stat import S_ISREG
from threading import Event
from typing import Final, cast

import aiohttp

_LOGGER = logging.getLogger(__name__)
_CHUNK_BYTES: Final[int] = 1 << 20
_HASH_CHUNK_BYTES: Final[int] = 8 << 20
_PROGRESS_MIN_INTERVAL_S: Final[float] = 0.25
_REQUEST_TIMEOUT_S: Final[float] = 60.0


class DownloadState(StrEnum):
    PRESENT = "present"
    DOWNLOADING = "downloading"
    VERIFYING = "verifying"
    DONE = "done"
    FAILED = "failed"
    CANCELLED = "cancelled"


@dataclass(frozen=True, slots=True)
class Progress:
    file: str
    state: DownloadState
    received: int
    total: int
    error: str | None = None


type ProgressSink = Callable[[Progress], None]


class LockError(Exception):
    pass


@dataclass(frozen=True, slots=True)
class Asset:
    name: str
    sha256: str
    url: str
    # What the release says this asset weighs. 0 means the lock predates the
    # field: callers must treat it as unknown, never as an empty file.
    size: int = 0


def resolve_lock_path() -> Path:
    """Where the lock lives differs between a checkout and a bundle.

    The build copies it to `Contents/Resources/db-bundle.lock.json`, next to
    the `app/` tree rather than under it, so a repo-relative path finds nothing
    once installed — and the download button would fail only for real users.
    """
    module_dir = Path(__file__).resolve().parent
    candidates = (
        # Bundle: .../Resources/app/desktop_app/platform/macos -> .../Resources
        module_dir.parents[3] / "db-bundle.lock.json",
        # Checkout: .../desktop_app/platform/macos -> repo root
        module_dir.parents[2] / "scripts" / "db-bundle.lock.json",
    )
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return candidates[-1]


def _as_object(value: object) -> dict[str, object] | None:
    if not isinstance(value, dict):
        return None
    items = cast(dict[object, object], value)
    return {str(key): item for key, item in items.items()}


def load_assets(lock_path: Path) -> tuple[Asset, ...]:
    """Read the same lock the installer reads; never guess a URL."""
    try:
        decoded: object = json.loads(lock_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise LockError(f"cannot read {lock_path}: {exc}") from exc
    payload = _as_object(decoded)
    if payload is None:
        raise LockError(f"{lock_path} is not an object")
    repo = payload.get("repo")
    tag = payload.get("tag")
    assets = _as_object(payload.get("assets"))
    if not isinstance(repo, str) or not isinstance(tag, str):
        raise LockError(f"{lock_path} has no repo/tag")
    if assets is None:
        raise LockError(f"{lock_path} has no assets")
    resolved: list[Asset] = []
    for name, raw_meta in assets.items():
        meta = _as_object(raw_meta)
        if meta is None:
            continue
        digest = meta.get("sha256")
        if not isinstance(digest, str):
            continue
        raw_size = meta.get("size")
        size = raw_size if isinstance(raw_size, int) and raw_size >= 0 else 0
        resolved.append(
            Asset(
                name=name,
                sha256=digest,
                url=f"https://github.com/{repo}/releases/download/{tag}/{name}",
                size=size,
            )
        )
    if not resolved:
        raise LockError(f"{lock_path} lists no usable assets")
    return tuple(sorted(resolved, key=lambda item: item.name))


def digest_of(path: Path, stop: Event | None = None) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(_HASH_CHUNK_BYTES), b""):
            if stop is not None and stop.is_set():
                raise InterruptedError("Checksum cancelled")
            hasher.update(chunk)
    return hasher.hexdigest()


@dataclass(slots=True)
class _IntegrityCheck:
    """Reuse a digest only while this operation still sees the same file."""

    stop: Event = field(default_factory=Event)
    verified: dict[Asset, tuple[int, ...]] = field(default_factory=dict)

    @staticmethod
    def identity(info: stat_result) -> tuple[int, ...]:
        return (
            info.st_dev,
            info.st_ino,
            info.st_size,
            info.st_mtime_ns,
            info.st_ctime_ns,
        )

    def matches(self, path: Path, asset: Asset) -> bool:
        try:
            info = path.stat()
            if not S_ISREG(info.st_mode):
                return False
            identity = self.identity(info)
            if self.verified.get(asset) == identity:
                return True
            if digest_of(path, self.stop) != asset.sha256:
                return False
            if self.identity(path.stat()) != identity:
                return False
            self.verified[asset] = identity
            return True
        except OSError:
            return False


class DatabaseDownloader:
    """One download at a time; a second request joins the one in flight."""

    def __init__(
        self,
        *,
        lock_path: Path,
        target_dir: Path,
        emit: ProgressSink,
        session_factory: Callable[[], aiohttp.ClientSession] | None = None,
    ) -> None:
        self._lock_path = lock_path
        self._target_dir = target_dir
        self._emit = emit
        self._session_factory = session_factory or aiohttp.ClientSession
        self._preparation: asyncio.Task[tuple[str, ...]] | None = None
        self._check = _IntegrityCheck()
        self._task: asyncio.Task[None] | None = None
        self._pending: dict[str, None] = {}

    @property
    def is_running(self) -> bool:
        return (self._preparation is not None and not self._check.stop.is_set()) or (
            self._task is not None and not self._task.done()
        )

    async def start(self) -> tuple[str, ...]:
        """Join an existing operation, including an in-flight integrity check."""
        if self._check.stop.is_set():
            await self.wait()
        if self._preparation is None:
            if self.is_running:
                return tuple(self._pending)
            self._check = _IntegrityCheck()
            self._preparation = asyncio.create_task(self._prepare(self._check))
        # A requester closing its socket does not cancel the user's download.
        return await asyncio.shield(self._preparation)

    def _inspect(
        self, check: _IntegrityCheck
    ) -> tuple[tuple[Asset, ...], tuple[str, ...]]:
        assets = load_assets(self._lock_path)
        missing = tuple(
            asset.name
            for asset in assets
            if not check.stop.is_set()
            and not check.matches(self._target_dir / asset.name, asset)
        )
        return assets, missing

    async def _prepare(self, check: _IntegrityCheck) -> tuple[str, ...]:
        try:
            assets, missing = await asyncio.to_thread(self._inspect, check)
            if check.stop.is_set():
                return ()
            if missing:
                self._pending = dict.fromkeys(missing)
                self._task = asyncio.create_task(self._run(assets))
            return missing
        finally:
            self._preparation = None

    def cancel(self) -> bool:
        if self._preparation is not None:
            # The worker owns only a read. Its late result cannot start a transfer.
            if self._check.stop.is_set():
                return False
            self._check.stop.set()
            self._emit(Progress("", DownloadState.CANCELLED, 0, 0, None))
            return True
        if not self.is_running or self._task is None:
            return False
        self._check.stop.set()
        if self._task.cancelling():
            return True
        self._task.cancel()
        # The task may still be queued and never enter its coroutine.
        self._emit(Progress("", DownloadState.CANCELLED, 0, 0, None))
        return True

    async def wait(self) -> None:
        if self._preparation is not None:
            # start() delivers manifest errors. Cleanup still has to drain the owner.
            with suppress(LockError):
                await asyncio.shield(self._preparation)
        task = self._task
        if task is None:
            return
        try:
            await asyncio.shield(task)
        except asyncio.CancelledError:
            if not task.cancelled():
                raise

    async def _run(self, assets: Sequence[Asset]) -> None:
        try:
            self._target_dir.mkdir(parents=True, exist_ok=True)
        except OSError as exc:
            self._emit(Progress("", DownloadState.FAILED, 0, 0, str(exc)))
            return
        try:
            async with self._session_factory() as session:
                for asset in assets:
                    await self._fetch_one(session, asset)
        except Exception as exc:  # a broken connection must not kill the daemon
            _LOGGER.exception("database download failed")
            self._emit(Progress("", DownloadState.FAILED, 0, 0, str(exc)))

    async def _fetch_one(self, session: aiohttp.ClientSession, asset: Asset) -> None:
        target = self._target_dir / asset.name
        # Remember the file we intend to repair. A different installer may
        # finish a new copy while this transfer is running.
        try:
            original = self._check.identity(target.stat())
        except FileNotFoundError:
            original = None
        if await asyncio.to_thread(self._check.matches, target, asset):
            self._pending.pop(asset.name, None)
            self._emit(Progress(asset.name, DownloadState.PRESENT, 0, 0, None))
            return
        partial = target.with_suffix(target.suffix + ".part")
        received = partial.stat().st_size if partial.is_file() else 0
        headers = {"Range": f"bytes={received}-"} if received else {}
        timeout = aiohttp.ClientTimeout(total=None, sock_read=_REQUEST_TIMEOUT_S)
        try:
            async with session.get(
                asset.url, headers=headers, timeout=timeout
            ) as response:
                if response.status == 416:
                    # The range is already complete; fall through to verifying.
                    received = partial.stat().st_size if partial.is_file() else 0
                elif response.status not in (200, 206):
                    self._emit(
                        Progress(
                            asset.name,
                            DownloadState.FAILED,
                            received,
                            0,
                            f"HTTP {response.status}",
                        )
                    )
                    return
                else:
                    if response.status == 200:
                        # The server ignored the range, so start over.
                        received = 0
                    total = received + (response.content_length or 0)
                    mode = "ab" if received and response.status == 206 else "wb"
                    loop = asyncio.get_running_loop()
                    last_emit = 0.0
                    self._emit(
                        Progress(
                            asset.name, DownloadState.DOWNLOADING, received, total, None
                        )
                    )
                    with partial.open(mode) as handle:
                        async for chunk in response.content.iter_chunked(_CHUNK_BYTES):
                            # Finish the in-flight write before closing the file on
                            # cancellation. A retry resumes precisely at that boundary.
                            writing = asyncio.create_task(
                                asyncio.to_thread(handle.write, chunk)
                            )
                            try:
                                await asyncio.shield(writing)
                            except asyncio.CancelledError:
                                await writing
                                raise
                            received += len(chunk)
                            now = loop.time()
                            if now - last_emit >= _PROGRESS_MIN_INTERVAL_S:
                                last_emit = now
                                self._emit(
                                    Progress(
                                        asset.name,
                                        DownloadState.DOWNLOADING,
                                        received,
                                        total,
                                        None,
                                    )
                                )
        except asyncio.CancelledError:
            raise
        except (aiohttp.ClientError, OSError) as exc:
            self._emit(
                Progress(asset.name, DownloadState.FAILED, received, 0, str(exc))
            )
            return

        self._emit(
            Progress(asset.name, DownloadState.VERIFYING, received, received, None)
        )
        try:
            actual = await asyncio.to_thread(digest_of, partial, self._check.stop)
        except OSError as exc:
            self._emit(
                Progress(asset.name, DownloadState.FAILED, received, 0, str(exc))
            )
            return
        if actual != asset.sha256:
            # A wrong file is worse than none: drop it rather than keep it.
            partial.unlink(missing_ok=True)
            self._emit(
                Progress(
                    asset.name,
                    DownloadState.FAILED,
                    received,
                    received,
                    "checksum mismatch",
                )
            )
            return
        try:
            # Linking creates a complete target atomically and never clobbers a
            # concurrent installation. We only replace a file we saw was invalid.
            target.hardlink_to(partial)
        except FileExistsError:
            if original is not None and self._check.identity(target.stat()) == original:
                partial.replace(target)
            elif await asyncio.to_thread(self._check.matches, target, asset):
                partial.unlink()
            else:
                raise OSError(
                    "Database changed during download. Retry to verify the new file."
                )
        except OSError as exc:
            # Some external volumes do not support hard links. Keep the existing
            # atomic rename installation path when the target is uncontested.
            if exc.errno not in (errno.ENOTSUP, errno.EPERM, errno.ENOSYS):
                raise
            if target.exists() and self._check.identity(target.stat()) != original:
                raise OSError(
                    "Database changed during download. Retry to verify the new file."
                ) from exc
            partial.replace(target)
        else:
            partial.unlink()
        self._pending.pop(asset.name, None)
        self._emit(Progress(asset.name, DownloadState.DONE, received, received, None))
