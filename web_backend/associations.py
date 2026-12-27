from __future__ import annotations

from collections.abc import AsyncIterator, Callable, Mapping
from contextlib import AbstractAsyncContextManager, asynccontextmanager
from typing import Annotated, Literal, Protocol
from urllib.parse import urlsplit

from fastapi import APIRouter, HTTPException, Path, Response
from pydantic import BaseModel, ConfigDict, Field, field_validator

from translate_logic.associations import AssociationEngine as SharedEngine

MAX_IMAGE_BYTES = 5 * 1024 * 1024
MAX_PREVIEW_BYTES = 512 * 1024
MEDIA_ID = r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$"
Budget = Callable[[], AbstractAsyncContextManager[None]]


class AssociationEngine(Protocol):
    async def suggest(
        self, word: str, meaning: str = "", pos: str = ""
    ) -> Mapping[str, object]: ...

    async def images(
        self, query: str, kind: str = "object", page: int = 1
    ) -> Mapping[str, object]: ...

    async def media(
        self, media_id: str, thumbnail: bool = False
    ) -> tuple[bytes, str]: ...

    async def close(self) -> None: ...


class RequestFields(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, str_strip_whitespace=True)

    @field_validator("word", "query", check_fields=False)
    @classmethod
    def plain_text(cls, value: str) -> str:
        if "://" in value or value.startswith(("//", "data:", "file:", "blob:")):
            raise ValueError("Введите слово или название места.")
        return value


class SuggestRequest(RequestFields):
    word: str = Field(min_length=1, max_length=200)
    meaning: str = Field(default="", max_length=300)
    pos: str = Field(default="", max_length=48)


class ImageRequest(RequestFields):
    query: str = Field(min_length=1, max_length=200)
    kind: Literal["object", "place"] = "object"
    page: int = Field(default=1, ge=1, le=50)


class Suggestions(BaseModel):
    synonyms: list[str]
    related: list[str]
    sounds: list[str]
    actions: list[str]


class ImageItem(BaseModel):
    id: str = Field(pattern=MEDIA_ID)
    title: str
    license: str
    author: str
    source: str

    @field_validator("source")
    @classmethod
    def source_link(cls, value: str) -> str:
        url = urlsplit(value)
        if url.scheme != "https" or not url.hostname or url.username or url.password:
            raise ValueError("Invalid source link")
        return value


class ImagePage(BaseModel):
    items: list[ImageItem]
    more: bool


def checked_image(data: bytes, mime: str, thumbnail: bool) -> Response:
    limit = MAX_PREVIEW_BYTES if thumbnail else MAX_IMAGE_BYTES
    valid = (
        (mime == "image/jpeg" and data.startswith(b"\xff\xd8\xff"))
        or (mime == "image/png" and data.startswith(b"\x89PNG\r\n\x1a\n"))
        or (mime == "image/webp" and data.startswith(b"RIFF") and data[8:12] == b"WEBP")
    )
    if not valid or len(data) > limit:
        raise ValueError("Invalid media")
    return Response(
        content=data,
        media_type=mime,
        headers={"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"},
    )


class AssociationRoutes:
    def __init__(self, budget: Budget, engine: AssociationEngine | None) -> None:
        self._engine = engine
        self._budget = budget
        self.router = APIRouter(prefix="/api")
        self.router.add_api_route("/associations", self.suggest, methods=["POST"])
        self.router.add_api_route("/images", self.images, methods=["POST"])
        self.router.add_api_route("/media/{media_id}", self.media, methods=["GET"])

    @asynccontextmanager
    async def request(self) -> AsyncIterator[AssociationEngine]:
        try:
            async with self._budget():
                if self._engine is None:
                    self._engine = SharedEngine()
                yield self._engine
        except KeyError as exc:
            raise HTTPException(404, "Срок ссылки истёк. Повторите поиск.") from exc
        except TimeoutError as exc:
            raise HTTPException(504, "Поиск занял слишком много времени.") from exc
        except (OSError, ValueError, RuntimeError) as exc:
            raise HTTPException(
                502, "Не удалось получить данные. Повторите поиск."
            ) from exc

    async def suggest(self, request: SuggestRequest) -> Suggestions:
        async with self.request() as engine:
            return Suggestions.model_validate(
                await engine.suggest(request.word, request.meaning, request.pos)
            )

    async def images(self, request: ImageRequest) -> ImagePage:
        async with self.request() as engine:
            page = ImagePage.model_validate(
                await engine.images(request.query, request.kind, request.page)
            )
            # Each source can contribute twelve items per page. Dropping half
            # here would make those images unreachable via "More".
            return ImagePage(items=page.items, more=page.more and request.page < 50)

    async def media(
        self, media_id: Annotated[str, Path(pattern=MEDIA_ID)], thumbnail: bool = False
    ) -> Response:
        async with self.request() as engine:
            data, mime = await engine.media(media_id, thumbnail)
            return checked_image(data, mime, thumbnail)

    async def close(self) -> None:
        if self._engine is not None:
            await self._engine.close()
            self._engine = None
