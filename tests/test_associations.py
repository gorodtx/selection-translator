from __future__ import annotations

import asyncio
from io import BytesIO
import json
import threading

from PIL import Image
import pytest

from translate_logic import associations as api


def _png() -> bytes:
    data = BytesIO()
    image = Image.new("RGBA", (500, 300), (20, 40, 60, 170))
    image.save(data, format="PNG")
    return data.getvalue()


def _openverse() -> bytes:
    row = {
        "title": "Goose",
        "url": "https://live.staticflickr.com/1/photo.jpg",
        "foreign_landing_url": "https://www.flickr.com/photos/test/1",
        "license": "by",
        "license_version": "4.0",
        "creator": "Author",
    }
    return json.dumps(
        {
            "page_count": 2,
            "results": [
                row,
                row,
                dict(row, url="https://127.0.0.1/image.jpg"),
                dict(row, url="https://live.staticflickr.com@evil.example/1.jpg"),
                dict(row, license="by-nd"),
                dict(row, creator=None),
                dict(row, foreign_landing_url="javascript:alert(1)"),
            ],
        }
    ).encode()


def _commons() -> bytes:
    image = {
        "mime": "image/png",
        "descriptionurl": "https://commons.wikimedia.org/wiki/File:Goose.png",
        "thumburl": "https://upload.wikimedia.org/goose.png",
        "extmetadata": {
            "LicenseShortName": {"value": "CC BY-SA 4.0"},
            "Artist": {"value": "<a>Jane &amp; John</a>"},
        },
    }
    return json.dumps(
        {
            "batchcomplete": True,
            "query": {
                "pages": [{"title": "File:Goose in a room", "imageinfo": [image]}]
            },
        }
    ).encode()


def test_commons_thumbnail_host_must_match_exactly() -> None:
    data = _commons().replace(b"upload.wikimedia.org", b"thumb.wikimedia.org")
    candidates, _ = api._commons(json.loads(data))
    assert len(candidates) == 1
    assert candidates[0].url == "https://thumb.wikimedia.org/goose.png"
    for domain in (b"thumb.wikimedia.org.example", b"thumb.wikimedia.org@127.0.0.1"):
        changed = data.replace(b"thumb.wikimedia.org", domain)
        assert not api._commons(json.loads(changed))[0]


def test_lexicon_gets_meaning_and_pos_off_event_loop(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    thread = threading.get_ident()

    def lookup(word: str, meaning: str, pos: str) -> api.Suggestions:
        assert threading.get_ident() != thread
        assert (word, meaning, pos) == ("bank", "river", "noun")
        return {
            "synonyms": ["shore"],
            "related": ["river"],
            "sounds": [],
            "actions": ["walk"],
        }

    monkeypatch.setattr(api, "_lookup", lookup)
    result = asyncio.run(api.AssociationEngine().suggest("bank", "river", "noun"))
    assert result["synonyms"] == ["shore"] and result["related"] == ["river"]


@pytest.mark.parametrize(
    ("query", "kind", "first", "later"),
    [
        ("pillow", "object", "Crochet pillow.jpg", "Market St, Pillow PA 01.JPG"),
        ("pillow", "object", "Crochet pillow 02.jpg", "Pillow Talk.jpg"),
        ("pillow", "object", "Crochet pillow.jpg", "Pillow MET DP158762.jpg"),
        ("pillow", "object", "Cotton pillow.JPG", "A girl with her pillow.jpg"),
        ("map", "object", "map.png", "road sign.jpg"),
        ("goose", "object", "goose_close-up.webp", "Goose.jpg"),
        ("cafe interior", "place", "cafe_interior_01.jpg", "Cafe.jpg"),
        ("bedroom", "place", "Hotel bedroom.jpg", "The Bedroom - WGA11695.jpg"),
        ("bank", "place", "inside the bank.jpg", "Bank.jpg"),
        ("red fox", "object", "Red fox on the road.png", "Fox isolated.png"),
    ],
)
def test_subject_priority(query: str, kind: str, first: str, later: str) -> None:
    words = set(api._words(query))
    assert api._relevance(words, first, kind) > api._relevance(words, later, kind)


def test_search_media_cache_and_expiry(monkeypatch: pytest.MonkeyPatch) -> None:
    async def exercise() -> None:
        clock = 0.0
        monkeypatch.setattr(api, "monotonic", lambda: clock)
        engine = api.AssociationEngine()
        calls: list[str] = []

        async def fetch(
            url: str, params: dict[str, str] | None = None
        ) -> tuple[bytes, str]:
            calls.append(url)
            if url == api._OPENVERSE:
                assert params is not None and params["q"] == "goose"
                return _openverse(), "application/json"
            if url == api._COMMONS:
                return _commons(), "application/json"
            assert url == "https://upload.wikimedia.org/goose.png"
            return _png(), "image/png"

        monkeypatch.setattr(engine, "_fetch", fetch)
        result = await engine.images("goose", "place")
        assert result["more"]
        first, second = result["items"]
        assert first["author"] == "Jane & John" and second["license"] == "CC BY 4.0"
        assert set(first) == {"id", "title", "author", "license", "source"}
        assert first["id"] != second["id"] and "https" not in first["id"]
        assert await engine.images("  goose ", "place") == result
        data, mime = await engine.media(first["id"], True)
        assert mime == "image/png" and Image.open(BytesIO(data)).size == (240, 144)
        assert (data, mime) == await engine.media(first["id"], True)
        assert len(calls) == 3
        with pytest.raises(KeyError):
            await engine.media("https://127.0.0.1/image")
        clock = 901.0
        with pytest.raises(KeyError):
            await engine.media(first["id"])
        await engine.close()
        with pytest.raises(OSError):
            await engine.images("goose")

    asyncio.run(exercise())


def test_image_validation() -> None:
    data = _png()
    for bad, mime in [
        (b"garbage", "image/png"),
        (data[:64], "image/png"),
        (data, "image/jpeg"),
    ]:
        with pytest.raises(ValueError):
            api._decode(bad, mime, False)
    image = Image.new("RGB", (2400, 1000))
    output = BytesIO()
    exif = Image.Exif()
    exif[274] = 6
    image.save(output, "JPEG", exif=exif)
    decoded, mime = api._decode(output.getvalue(), "image/jpeg", False)
    assert mime == "image/jpeg"
    result = Image.open(BytesIO(decoded))
    assert result.size == (667, 1600)
    assert not result.getexif()


def test_offline_partial_empty_and_cancellation(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def exercise() -> None:
        engine = api.AssociationEngine()
        mode = "partial"
        started, stopped = asyncio.Event(), asyncio.Event()

        async def fetch(
            url: str, params: dict[str, str] | None = None
        ) -> tuple[bytes, str]:
            if mode == "cancel":
                started.set()
                try:
                    await asyncio.sleep(10)
                finally:
                    stopped.set()
            if url == api._OPENVERSE and mode != "offline":
                return (
                    _openverse() if mode == "partial" else b'{"results":[]}',
                    "application/json",
                )
            raise OSError("offline")

        monkeypatch.setattr(engine, "_fetch", fetch)
        assert len((await engine.images("goose"))["items"]) == 1
        mode = "offline"
        with pytest.raises(OSError):
            await engine.images("cafe")
        mode = "empty"
        assert await engine.images("cafe") == {"items": [], "more": False}
        mode = "cancel"
        task = asyncio.create_task(engine.images("room"))
        await started.wait()
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert stopped.is_set()
        await engine.close()

    asyncio.run(exercise())


@pytest.mark.parametrize(
    "query,kind,page",
    [
        ("", "object", 1),
        ("word", "bad", 1),
        ("word", "place", 0),
        ("word", "object", True),
    ],
)
def test_bad_request(query: str, kind: str, page: int) -> None:
    with pytest.raises(ValueError):
        asyncio.run(api.AssociationEngine().images(query, kind, page))


def test_one_download_for_parallel_preview_and_canvas(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def exercise() -> None:
        engine = api.AssociationEngine()
        downloads = 0

        async def fetch(
            url: str, params: dict[str, str] | None = None
        ) -> tuple[bytes, str]:
            nonlocal downloads
            if params is not None:
                return (
                    _openverse() if url == api._OPENVERSE else _commons(),
                    "application/json",
                )
            downloads += 1
            await asyncio.sleep(0)
            return _png(), "image/png"

        monkeypatch.setattr(engine, "_fetch", fetch)
        row = await engine.images("goose")
        mid = row["items"][0]["id"]
        preview, full, again = await asyncio.gather(
            engine.media(mid, True), engine.media(mid), engine.media(mid, True)
        )
        assert preview == again
        assert Image.open(BytesIO(preview[0])).size == (240, 144)
        assert Image.open(BytesIO(full[0])).size == (500, 300)
        assert downloads == 1
        await engine.close()
        assert not engine._media and not engine._locks

    asyncio.run(exercise())


def test_complete_row_does_not_wait_for_stalled_provider(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def exercise() -> None:
        engine = api.AssociationEngine()
        finished = asyncio.Event()

        async def search(provider: str, query: str, page: int) -> api._Page:
            if provider == api._COMMONS:
                try:
                    await asyncio.Event().wait()
                finally:
                    finished.set()
            return (
                [
                    api._Candidate(
                        f"https://live.staticflickr.com/{n}.jpg",
                        f"https://www.flickr.com/photos/{n}",
                        "goose",
                        "CC0",
                        "",
                    )
                    for n in range(6)
                ],
                False,
            )

        monkeypatch.setattr(engine, "_search", search)
        row = await asyncio.wait_for(engine.images("goose"), 2)
        assert len(row["items"]) == 6 and finished.is_set()
        await engine.close()

    asyncio.run(exercise())


@pytest.mark.parametrize(
    ("error", "second_busy", "requests"),
    [
        ("cirrussearch-too-busy-error", False, 2),
        ("cirrussearch-too-busy-error", True, 2),
        ("badquery", False, 1),
    ],
)
def test_commons_retries_only_transient_overload_once(
    monkeypatch: pytest.MonkeyPatch, error: str, second_busy: bool, requests: int
) -> None:
    from unittest.mock import AsyncMock

    async def exercise() -> None:
        monkeypatch.setenv("TRANSLATOR_IMAGE_SOURCE", "commons")
        engine = api.AssociationEngine()
        unavailable = json.dumps({"error": {"code": error}}).encode()
        calls: list[dict[str, str]] = []
        delay = AsyncMock()
        monkeypatch.setattr(asyncio, "sleep", delay)

        async def fetch(url: str, params: dict[str, str]) -> tuple[bytes, str]:
            assert url == api._COMMONS
            calls.append(params.copy())
            reply = unavailable if len(calls) == 1 or second_busy else _commons()
            return reply, "application/json"

        monkeypatch.setattr(engine, "_fetch", fetch)
        if requests == 2 and not second_busy:
            assert (await engine.images("cafe interior", "place"))["items"]
        else:
            with pytest.raises(OSError):
                await engine.images("cafe interior", "place")
        assert len(calls) == requests and calls[0] == calls[-1]
        if requests == 2:
            delay.assert_awaited_once_with(1)
        else:
            delay.assert_not_awaited()
        await engine.close()

    asyncio.run(exercise())


def test_commons_respects_retry_after_even_on_http_200(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from unittest.mock import AsyncMock, MagicMock

    async def exercise() -> None:
        monkeypatch.setenv("TRANSLATOR_IMAGE_SOURCE", "commons")
        clock = 1.0
        monkeypatch.setattr(api, "monotonic", lambda: clock)
        session = MagicMock()
        session.close = AsyncMock()
        response = session.get.return_value.__aenter__.return_value
        response.status = 200
        response.content_type = "application/json"
        response.content_length = None
        response.headers = {"Retry-After": "30"}
        response.content = MagicMock()
        chunks = response.content.iter_chunked.return_value
        chunks.__aiter__.return_value = [
            b'{"error":{"code":"cirrussearch-too-busy-error"}}'
        ]
        engine = api.AssociationEngine()
        engine._session = session
        for word in ("goose", "cafe interior"):
            with pytest.raises(OSError):
                await engine.images(word)
            clock += 15
        assert session.get.call_count == 1
        response.headers = {}
        chunks.__aiter__.return_value = [_commons()]
        assert (await engine.images("cafe interior"))["items"]
        assert session.get.call_count == 2
        await engine.close()

    asyncio.run(exercise())


def test_cancelling_a_commons_search_releases_the_next_row(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    async def exercise() -> None:
        monkeypatch.setenv("TRANSLATOR_IMAGE_SOURCE", "commons")
        engine = api.AssociationEngine()
        started = asyncio.Event()
        calls: list[str] = []

        async def fetch(url: str, params: dict[str, str]) -> tuple[bytes, str]:
            calls.append(params["gsrsearch"])
            if len(calls) == 1:
                started.set()
                await asyncio.Event().wait()
            return _commons(), "application/json"

        monkeypatch.setattr(engine, "_fetch", fetch)
        first = asyncio.create_task(engine.images("goose"))
        await asyncio.wait_for(started.wait(), 1)
        second = asyncio.create_task(engine.images("cafe interior", "place"))
        await asyncio.sleep(0.01)
        assert calls == ["goose"]
        first.cancel()
        with pytest.raises(asyncio.CancelledError):
            await first
        assert (await asyncio.wait_for(second, 1))["items"]
        assert calls == ["goose", "cafe interior"]
        await engine.close()

    asyncio.run(exercise())


def test_rate_limited_source_waits_without_hiding_other_results(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from unittest.mock import AsyncMock, MagicMock

    async def exercise() -> None:
        clock = 1.0
        monkeypatch.setattr(api, "monotonic", lambda: clock)
        session = MagicMock()
        session.close = AsyncMock()
        response = session.get.return_value.__aenter__.return_value
        response.status = 429
        response.headers = {"Retry-After": "83330"}
        engine = api.AssociationEngine()
        engine._session = session
        original = engine._fetch

        async def fetch(
            url: str, params: dict[str, str] | None = None
        ) -> tuple[bytes, str]:
            if url == api._COMMONS:
                return _commons(), "application/json"
            return await original(url, params)

        monkeypatch.setattr(engine, "_fetch", fetch)
        assert (await engine.images("goose"))["items"]
        clock += 83329
        assert (await engine.images("pillow"))["items"]
        assert session.get.call_count == 1
        clock += 1
        assert (await engine.images("bedroom", "place"))["items"]
        assert session.get.call_count == 2
        await engine.close()

    asyncio.run(exercise())


def test_retry_delay_and_single_provider_setting(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(api, "time", lambda: 0.0)
    assert api._retry_delay("Thu, 01 Jan 1970 01:00:00 GMT") == 3600
    assert api._retry_delay(None) == api._retry_delay("invalid") == 60
    assert api._retry_delay("15") == 15
    for setting, allowed in [
        ("openverse", (api._OPENVERSE,)),
        ("commons", (api._COMMONS,)),
        ("https://example.invalid", (api._OPENVERSE, api._COMMONS)),
    ]:
        monkeypatch.setenv("TRANSLATOR_IMAGE_SOURCE", setting)
        assert api.AssociationEngine()._sources == allowed
