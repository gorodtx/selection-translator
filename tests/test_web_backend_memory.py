from __future__ import annotations

import asyncio
from pathlib import Path

import httpx
import pytest

from translate_logic.domain.models import TranslationResult
from web_backend import app as module
from web_backend.app import create_app
from web_backend.associations import MAX_IMAGE_BYTES, MAX_PREVIEW_BYTES


class FixtureEngine:
    def __init__(self) -> None:
        self.calls: list[tuple[object, ...]] = []
        self.closed = False

    async def suggest(
        self, word: str, meaning: str = "", pos: str = ""
    ) -> dict[str, object]:
        self.calls.append((word, meaning, pos))
        return {"synonyms": [word], "related": [], "sounds": [], "actions": []}

    async def images(
        self, query: str, kind: str = "object", page: int = 1
    ) -> dict[str, object]:
        self.calls.append((query, kind, page))
        if query == "empty":
            return {"items": [], "more": False}
        if query == "slow":
            await asyncio.sleep(1)
        if query == "offline":
            raise OSError("private diagnostic")
        return {
            "items": [
                {
                    "id": "item-1",
                    "title": query,
                    "source": "https://example.org/item",
                    "license": "CC0",
                    "author": "Example",
                    "private": "internal",
                }
            ],
            "more": True,
        }

    async def media(self, media_id: str, thumbnail: bool = False) -> tuple[bytes, str]:
        self.calls.append((media_id, thumbnail))
        if media_id == "expired":
            raise KeyError(media_id)
        if media_id == "bad":
            return b"not an image", "image/png"
        if media_id == "svg":
            return b"<svg/>", "image/svg+xml"
        header = b"\x89PNG\r\n\x1a\n"
        if media_id == "oversized":
            return header + bytes(
                MAX_PREVIEW_BYTES if thumbnail else MAX_IMAGE_BYTES
            ), "image/png"
        return header + bytes([thumbnail]), "image/png"

    async def close(self) -> None:
        self.closed = True


def test_memory_contract_and_isolation(tmp_path: Path) -> None:
    async def translate(_text: str) -> TranslationResult:
        return TranslationResult.empty()

    async def scenario() -> None:
        engine = FixtureEngine()
        app = create_app(db_dir=tmp_path, engine=translate, association_engine=engine)
        async with (
            app.router.lifespan_context(app),
            httpx.AsyncClient(
                transport=httpx.ASGITransport(app=app), base_url="http://test"
            ) as client,
        ):
            assert (
                await client.post("/api/translate", json={"text": "bank"})
            ).status_code == 200
            assert engine.calls == []
            suggestions = await client.post(
                "/api/associations",
                json={"word": " bank ", "meaning": "берег", "pos": "noun"},
            )
            assert suggestions.json()["synonyms"] == ["bank"]
            images = await client.post(
                "/api/images",
                json={"query": "cafe interior", "kind": "place", "page": 2},
            )
            assert images.json()["items"][0]["id"] == "item-1"
            assert "private" not in images.text
            assert (
                await client.post("/api/images", json={"query": "empty"})
            ).json() == {
                "items": [],
                "more": False,
            }
            for thumbnail in (False, True):
                result = await client.get(
                    "/api/media/item-1", params={"thumbnail": thumbnail}
                )
                assert result.status_code == 200
                assert result.headers["content-type"] == "image/png"
                assert result.headers["cache-control"] == "no-store"
                assert result.content[-1] == thumbnail
            assert engine.calls == [
                ("bank", "берег", "noun"),
                ("cafe interior", "place", 2),
                ("empty", "object", 1),
                ("item-1", False),
                ("item-1", True),
            ]
            assert not engine.closed
        assert engine.closed

    asyncio.run(scenario())


def test_memory_rejects_private_or_unbounded_input(tmp_path: Path) -> None:
    async def scenario() -> None:
        engine = FixtureEngine()
        app = create_app(db_dir=tmp_path, association_engine=engine)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            for payload in (
                {"query": " "},
                {"query": "x" * 201},
                {"query": "https://example.org/photo"},
                {"query": "goose", "page": 0},
                {"query": "goose", "page": 1.1},
                {"query": "goose", "page": 51},
                {"query": "goose", "kind": "other"},
                {"query": "goose", "photo": "data:image/png;base64,abc"},
                {"query": "goose", "latitude": 10, "longitude": 20},
            ):
                assert (
                    await client.post("/api/images", json=payload)
                ).status_code == 422
            assert (
                await client.post("/api/associations", json={"word": ""})
            ).status_code == 422
            assert (
                await client.post("/api/images", content=b"x" * 4097)
            ).status_code == 413
            assert (
                await client.get("/api/media/https%3A%2F%2Fexample.org")
            ).status_code == 404
            assert (await client.get("/api/media/a%20b")).status_code == 422
            assert engine.calls == []

    asyncio.run(scenario())


def test_memory_failures_recover(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(module, "REQUEST_TIMEOUT", 0.02)

    async def scenario() -> None:
        engine = FixtureEngine()
        app = create_app(db_dir=tmp_path, association_engine=engine)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            for query, code in (("slow", 504), ("offline", 502), ("empty", 200)):
                response = await client.post("/api/images", json={"query": query})
                assert response.status_code == code
                assert "private diagnostic" not in response.text
            for name, code in (
                ("expired", 404),
                ("bad", 502),
                ("svg", 502),
                ("oversized", 502),
                ("oversized?thumbnail=true", 502),
                ("item-1", 200),
            ):
                assert (await client.get(f"/api/media/{name}")).status_code == code

    asyncio.run(scenario())


def test_image_and_translation_requests_share_budget(tmp_path: Path) -> None:
    async def scenario() -> None:
        ready = asyncio.Event()
        release = asyncio.Event()
        count = 0

        class MediaEngine(FixtureEngine):
            async def media(
                self, media_id: str, thumbnail: bool = False
            ) -> tuple[bytes, str]:
                nonlocal count
                count += 1
                if count == module.MAX_CONCURRENT:
                    ready.set()
                await release.wait()
                return await super().media(media_id, thumbnail)

        async def translate(_text: str) -> TranslationResult:
            return TranslationResult.empty()

        app = create_app(
            db_dir=tmp_path, engine=translate, association_engine=MediaEngine()
        )
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            jobs = [
                asyncio.create_task(client.get(f"/api/media/item-{index}"))
                for index in range(module.MAX_CONCURRENT)
            ]
            try:
                await asyncio.wait_for(ready.wait(), timeout=2)
                blocked = await client.post("/api/translate", json={"text": "bank"})
                assert blocked.status_code == 503
                assert blocked.headers["retry-after"] == "2"
            finally:
                release.set()
                responses = await asyncio.gather(*jobs)
            assert all(response.status_code == 200 for response in responses)
            assert (
                await client.post("/api/translate", json={"text": "bank"})
            ).status_code == 200

    asyncio.run(scenario())


def test_web_uses_bundled_dictionary_with_no_external_services(tmp_path: Path) -> None:
    async def scenario() -> None:
        app = create_app(db_dir=tmp_path)
        async with (
            app.router.lifespan_context(app),
            httpx.AsyncClient(
                transport=httpx.ASGITransport(app=app), base_url="http://test"
            ) as client,
        ):
            for word, meaning, key, expected in (
                ("bank", "берег", "synonyms", "riverbank"),
                ("bank", "банк", "related", "cash"),
                ("pillow", "подушка", "sounds", "пила"),
            ):
                answer = await client.post(
                    "/api/associations",
                    json={"word": word, "meaning": meaning, "pos": "noun"},
                )
                assert answer.status_code == 200 and expected in answer.json()[key]
            assert (await client.get("/api/media/unknown")).status_code == 404

    asyncio.run(scenario())
