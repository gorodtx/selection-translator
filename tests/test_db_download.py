"""Fetching the offline bases from inside the app."""

from __future__ import annotations

import asyncio
from collections.abc import Coroutine, Sequence
import hashlib
import json
import threading
from pathlib import Path
from typing import cast

import pytest

from desktop_app.platform.macos.db_download import (
    Asset,
    DatabaseDownloader,
    DownloadState,
    LockError,
    Progress,
    digest_of,
    load_assets,
    resolve_lock_path,
)


def _lock(tmp_path: Path, assets: dict[str, str]) -> Path:
    path = tmp_path / "db-bundle.lock.json"
    path.write_text(
        json.dumps(
            {
                "repo": "gorodtx/selection_translator_anki",
                "tag": "db-test",
                "assets": {
                    name: {"name": name, "sha256": d} for name, d in assets.items()
                },
            }
        ),
        encoding="utf-8",
    )
    return path


def test_urls_and_digests_come_from_the_lock(tmp_path: Path) -> None:
    path = _lock(tmp_path, {"primary.sqlite3": "aa", "fallback.sqlite3": "bb"})

    assets = load_assets(path)

    assert [a.name for a in assets] == ["fallback.sqlite3", "primary.sqlite3"]
    assert assets[0].url == (
        "https://github.com/gorodtx/selection_translator_anki/releases/download/"
        "db-test/fallback.sqlite3"
    )


def test_the_real_lock_in_this_repo_parses() -> None:
    assets = load_assets(resolve_lock_path())

    assert {a.name for a in assets} == {
        "primary.sqlite3",
        "fallback.sqlite3",
        "definitions_pack.sqlite3",
    }
    assert all(len(a.sha256) == 64 for a in assets)
    # Onboarding shows the download's weight before starting it, so the lock
    # has to carry real sizes. Checked against the release assets and against
    # the installed files, which agreed byte for byte.
    assert all(a.size > 0 for a in assets)
    assert sum(a.size for a in assets) == 1_896_546_304


def test_a_lock_without_sizes_still_loads() -> None:
    """Older locks predate the field; they must not become unusable."""
    import json as _json
    import tempfile

    with tempfile.TemporaryDirectory() as raw:
        path = Path(raw) / "db-bundle.lock.json"
        path.write_text(
            _json.dumps(
                {
                    "repo": "r",
                    "tag": "t",
                    "assets": {
                        "primary.sqlite3": {"name": "primary.sqlite3", "sha256": "aa"}
                    },
                }
            ),
            encoding="utf-8",
        )

        assets = load_assets(path)

    assert assets[0].size == 0, "unknown, and callers must read it as unknown"


@pytest.mark.parametrize(
    "payload",
    ['{"repo": "r"}', "[]", '{"repo": "r", "tag": "t", "assets": {}}', "not json"],
)
def test_a_malformed_lock_is_refused_not_guessed(tmp_path: Path, payload: str) -> None:
    path = tmp_path / "lock.json"
    path.write_text(payload, encoding="utf-8")

    with pytest.raises(LockError):
        load_assets(path)


def test_a_file_that_already_matches_is_not_fetched_again(tmp_path: Path) -> None:
    body = b"already here"
    digest = hashlib.sha256(body).hexdigest()
    store = tmp_path / "db"
    store.mkdir()
    (store / "primary.sqlite3").write_bytes(body)
    events: list[Progress] = []

    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {"primary.sqlite3": digest}),
        target_dir=store,
        emit=events.append,
    )

    async def scenario() -> tuple[str, ...]:
        pending = await downloader.start()
        await downloader.wait()
        return pending

    assert asyncio.run(scenario()) == ()
    # Nothing was started, so no session was ever opened.
    assert events == []


def test_a_missing_file_is_downloaded_and_verified(tmp_path: Path) -> None:
    body = b"x" * 4096
    digest = hashlib.sha256(body).hexdigest()
    store = tmp_path / "db"
    events: list[Progress] = []
    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {"primary.sqlite3": digest}),
        target_dir=store,
        emit=events.append,
        session_factory=lambda: cast("object", _FakeSession({"primary.sqlite3": body})),  # type: ignore[arg-type]
    )

    async def scenario() -> None:
        assert await downloader.start() == ("primary.sqlite3",)
        await downloader.wait()

    asyncio.run(scenario())

    assert (store / "primary.sqlite3").read_bytes() == body
    assert not list(store.glob("*.part")), "the partial file was left behind"
    states = [event.state for event in events]
    assert DownloadState.DOWNLOADING in states
    assert states[-1] is DownloadState.DONE


def test_a_wrong_checksum_leaves_no_file_behind(tmp_path: Path) -> None:
    """A wrong base is worse than none: it would be read as if it were right."""
    store = tmp_path / "db"
    events: list[Progress] = []
    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {"primary.sqlite3": "0" * 64}),
        target_dir=store,
        emit=events.append,
        session_factory=lambda: cast(
            "object", _FakeSession({"primary.sqlite3": b"junk"})
        ),  # type: ignore[arg-type]
    )

    async def scenario() -> None:
        await downloader.start()
        await downloader.wait()

    asyncio.run(scenario())

    assert not (store / "primary.sqlite3").exists()
    assert not list(store.glob("*.part"))
    assert events[-1].state is DownloadState.FAILED
    assert events[-1].error == "checksum mismatch"


def test_an_http_error_is_reported_not_raised(tmp_path: Path) -> None:
    store = tmp_path / "db"
    events: list[Progress] = []
    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {"primary.sqlite3": "0" * 64}),
        target_dir=store,
        emit=events.append,
        session_factory=lambda: cast("object", _FakeSession({}, status=404)),  # type: ignore[arg-type]
    )

    async def scenario() -> None:
        await downloader.start()
        await downloader.wait()

    asyncio.run(scenario())

    assert events[-1].state is DownloadState.FAILED
    assert "404" in (events[-1].error or "")


def test_digest_of_reads_large_files_in_chunks(tmp_path: Path) -> None:
    path = tmp_path / "big"
    body = b"ab" * (5 << 20)
    path.write_bytes(body)

    assert digest_of(path) == hashlib.sha256(body).hexdigest()


def test_a_second_request_joins_the_one_in_flight(tmp_path: Path) -> None:
    body = b"y" * 2048
    digest = hashlib.sha256(body).hexdigest()
    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {"primary.sqlite3": digest}),
        target_dir=tmp_path / "db",
        emit=lambda progress: None,
        session_factory=lambda: cast(
            "object", _FakeSession({"primary.sqlite3": body}, delay=0.05)
        ),  # type: ignore[arg-type]
    )

    async def scenario() -> tuple[bool, bool]:
        await downloader.start()
        first = downloader.is_running
        await downloader.start()  # must not spawn a second task
        second = downloader.is_running
        await downloader.wait()
        return first, second

    first, second = asyncio.run(scenario())

    assert first and second
    assert not downloader.is_running


@pytest.mark.parametrize("cancel", [True, False])
def test_slow_integrity_check_leaves_ipc_free_and_is_shared(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, cancel: bool
) -> None:
    store = tmp_path / "db"
    store.mkdir()
    (store / "primary.sqlite3").write_bytes(b"existing")
    started = threading.Event()
    finish = threading.Event()
    events: list[Progress] = []
    calls: list[Path] = []

    def checksum(path: Path, stop: threading.Event) -> str:
        calls.append(path)
        started.set()
        assert finish.wait(3)
        return "match"

    monkeypatch.setattr("desktop_app.platform.macos.db_download.digest_of", checksum)
    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {"primary.sqlite3": "match"}),
        target_dir=store,
        emit=events.append,
    )

    async def scenario() -> None:
        first = asyncio.create_task(downloader.start())
        try:
            assert await asyncio.to_thread(started.wait, 2)
            second = asyncio.create_task(downloader.start())
            await asyncio.sleep(0)
            assert downloader.is_running and not first.done() and not second.done()
            # Losing one IPC requester must not cancel the shared operation.
            first.cancel()
            with pytest.raises(asyncio.CancelledError):
                await first
            if cancel:
                assert downloader.cancel()
                assert not downloader.is_running
        finally:
            finish.set()
        assert await second == ()
        await downloader.wait()

    asyncio.run(scenario())
    assert calls == [store / "primary.sqlite3"]
    assert [event.state for event in events] == (
        [DownloadState.CANCELLED] if cancel else []
    )


# --- a session stand-in, so no test touches the network ------------------------


@pytest.mark.parametrize("replace", [False, True])
def test_existing_base_reuses_one_digest_until_the_file_changes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, replace: bool
) -> None:
    store = tmp_path / "db"
    store.mkdir()
    existing = store / "b.sqlite3"
    existing.write_bytes(b"good")
    calls: list[Path] = []
    events: list[Progress] = []

    def checksum(path: Path, stop: threading.Event) -> str:
        calls.append(path)
        return digest_of(path, stop)

    def on_progress(event: Progress) -> None:
        events.append(event)
        if replace and event.file == "a.sqlite3" and event.state is DownloadState.DONE:
            existing.write_bytes(b"changed")

    monkeypatch.setattr("desktop_app.platform.macos.db_download.digest_of", checksum)
    bodies = {"a.sqlite3": b"new", existing.name: b"good"}
    downloader = DatabaseDownloader(
        lock_path=_lock(
            tmp_path,
            {name: hashlib.sha256(body).hexdigest() for name, body in bodies.items()},
        ),
        target_dir=store,
        emit=on_progress,
        session_factory=lambda: cast("object", _FakeSession(bodies)),  # type: ignore[arg-type]
    )

    async def scenario() -> None:
        assert await downloader.start() == ("a.sqlite3",)
        await downloader.wait()

    asyncio.run(scenario())
    assert existing.read_bytes() == b"good"
    assert calls.count(existing) == (2 if replace else 1)
    assert events[-1].state is (
        DownloadState.DONE if replace else DownloadState.PRESENT
    )


def test_matching_install_during_transfer_keeps_its_inode(tmp_path: Path) -> None:
    name = "test.sqlite3"
    body = b"example"
    target = tmp_path / "store" / name
    installed: list[int] = []

    def competing_install(event: Progress) -> None:
        if event.state is DownloadState.VERIFYING:
            target.write_bytes(body)
            installed.append(target.stat().st_ino)

    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {name: hashlib.sha256(body).hexdigest()}),
        target_dir=target.parent,
        emit=competing_install,
        session_factory=lambda: cast("object", _FakeSession({name: body})),  # type: ignore[arg-type]
    )

    async def scenario() -> None:
        assert await downloader.start() == (name,)
        await downloader.wait()

    asyncio.run(scenario())
    assert installed == [target.stat().st_ino]
    assert (
        target.read_bytes() == body and not target.with_suffix(".sqlite3.part").exists()
    )


def test_cancel_before_first_transfer_step_reports_once_and_can_restart(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    name = "test.sqlite3"
    body = b"example"
    events: list[Progress] = []
    downloader = DatabaseDownloader(
        lock_path=_lock(tmp_path, {name: hashlib.sha256(body).hexdigest()}),
        target_dir=tmp_path / "store",
        emit=events.append,
        session_factory=lambda: cast("object", _FakeSession({name: body})),  # type: ignore[arg-type]
    )
    transfer = downloader._run

    def cancel_before_run(assets: Sequence[Asset]) -> Coroutine[object, object, None]:
        asyncio.get_running_loop().call_soon(downloader.cancel)
        return transfer(assets)

    async def scenario() -> None:
        with monkeypatch.context() as scoped:
            scoped.setattr(downloader, "_run", cancel_before_run)
            await downloader.start()
            await downloader.wait()
        assert [event.state for event in events] == [DownloadState.CANCELLED]
        assert await downloader.start() == (name,)
        await downloader.wait()
        assert events[-1].state is DownloadState.DONE

    asyncio.run(scenario())


class _FakeResponse:
    def __init__(self, body: bytes, status: int, delay: float) -> None:
        self._body = body
        self.status = status
        self._delay = delay

    @property
    def content_length(self) -> int:
        return len(self._body)

    @property
    def content(self) -> "_FakeResponse":
        return self

    async def iter_chunked(self, size: int):  # noqa: ANN201 - async generator
        for start in range(0, len(self._body), size):
            if self._delay:
                await asyncio.sleep(self._delay)
            yield self._body[start : start + size]

    async def __aenter__(self) -> "_FakeResponse":
        return self

    async def __aexit__(self, *_: object) -> None:
        return None


class _FakeSession:
    def __init__(
        self, bodies: dict[str, bytes], status: int = 200, delay: float = 0.0
    ) -> None:
        self._bodies = bodies
        self._status = status
        self._delay = delay

    def get(self, url: str, **_: object) -> _FakeResponse:
        name = url.rsplit("/", 1)[-1]
        body = self._bodies.get(name, b"")
        return _FakeResponse(body, self._status, self._delay)

    async def __aenter__(self) -> "_FakeSession":
        return self

    async def __aexit__(self, *_: object) -> None:
        return None
