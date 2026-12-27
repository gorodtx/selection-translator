"""Keyless mnemonic suggestions and short-lived, licensed image references."""

from __future__ import annotations

import asyncio
from collections import OrderedDict
from collections.abc import Mapping
from dataclasses import dataclass
from email.utils import parsedate_to_datetime
from html import unescape
from io import BytesIO
import json
import os
import re
from time import monotonic, time
from typing import TypedDict, cast
from urllib.parse import urlsplit
from uuid import uuid4

import aiohttp
from PIL import Image, ImageOps

from .memory_lexicon import Suggestions as Suggestions, lookup as _lookup


class ImageItem(TypedDict):
    id: str
    title: str
    source: str
    license: str
    author: str


class ImagePage(TypedDict):
    items: list[ImageItem]
    more: bool


@dataclass(frozen=True, slots=True)
class _Candidate:
    url: str
    source: str
    title: str
    license: str
    author: str


type _Record = Mapping[str, object]
type _Page = tuple[list[_Candidate], bool]
type _Media = tuple[bytes, str]

_OPENVERSE = "https://api.openverse.org/v1/images/"
_COMMONS = "https://commons.wikimedia.org/w/api.php"
_MEDIA_HOSTS = frozenset(
    {"upload.wikimedia.org", "thumb.wikimedia.org", "live.staticflickr.com"}
)
_PAGE_HOSTS = frozenset({"commons.wikimedia.org", "www.flickr.com", "flickr.com"})
_LIMIT = 5 * 1024 * 1024
_PAGE_SIZE = 12
_TTL = 900
_LICENSE = re.compile(
    r"(?:CC0(?: 1\.0)?|Public domain|PDM|CC BY(?:-SA)? [1-4]\.0|CC BY(?:-SA)? 2\.5)",
    re.I,
)


def _record(value: object) -> _Record:
    return cast(_Record, value) if isinstance(value, dict) else {}


def _records(value: object) -> list[_Record]:
    return (
        [_record(item) for item in cast(list[object], value)]
        if isinstance(value, list)
        else []
    )


def _text(value: object) -> str:
    if not isinstance(value, str):
        return ""
    return " ".join(unescape(re.sub(r"<[^>]*>", "", value)).split())[:240]


def _retry_delay(value: str | None) -> float:
    """Support both forms of HTTP Retry-After without blocking the other source."""
    if value:
        if value.isascii() and value.isdecimal() and len(value) <= 10:
            return float(value)
        try:
            return max(0.0, parsedate_to_datetime(value).timestamp() - time())
        except (OSError, ValueError, TypeError, OverflowError):
            pass
    return 60.0


def _allowed(url: str, hosts: frozenset[str]) -> bool:
    if not url or len(url) > 2048 or any(ch.isspace() or ord(ch) < 32 for ch in url):
        return False
    try:
        parts = urlsplit(url)
    except ValueError:
        return False
    return (
        parts.scheme == "https"
        and parts.netloc in hosts
        and parts.path.startswith("/")
        and not parts.fragment
        and "\\" not in url
    )


def _candidate(
    url: object, source: object, title: object, license: str, author: object
) -> _Candidate | None:
    if (
        not isinstance(url, str)
        or not _allowed(url, _MEDIA_HOSTS)
        or not isinstance(source, str)
        or not _allowed(source, _PAGE_HOSTS)
        or not _LICENSE.fullmatch(license)
    ):
        return None
    creator = _text(author)
    if license.upper().startswith("CC BY") and not creator:
        return None
    return _Candidate(url, source, _text(title) or "Image", license, creator)


def _openverse(payload: _Record, page: int) -> _Page:
    items: list[_Candidate] = []
    for row in _records(payload.get("results")):
        code = _text(row.get("license")).lower()
        version = _text(row.get("license_version"))
        if code not in {"cc0", "pdm", "by", "by-sa"}:
            continue
        license = (
            f"CC {code.upper()} {version}" if code.startswith("by") else code.upper()
        )
        candidate = _candidate(
            row.get("url"),
            row.get("foreign_landing_url"),
            row.get("title"),
            license,
            row.get("creator"),
        )
        if candidate is not None:
            items.append(candidate)
    count = payload.get("page_count")
    return items, type(count) is int and page < count


def _commons(payload: _Record) -> _Page:
    items: list[_Candidate] = []
    pages = _records(_record(payload.get("query")).get("pages"))
    for row in pages:
        info = _records(row.get("imageinfo"))
        if not info or info[0].get("mime") not in {
            "image/jpeg",
            "image/png",
            "image/webp",
        }:
            continue
        image = info[0]
        metadata = _record(image.get("extmetadata"))

        def field(name: str) -> str:
            return _text(_record(metadata.get(name)).get("value"))

        if field("Restrictions"):
            continue
        candidate = _candidate(
            image.get("thumburl") or image.get("url"),
            image.get("descriptionurl"),
            _text(row.get("title")).removeprefix("File:"),
            field("LicenseShortName"),
            field("Artist"),
        )
        if candidate is not None:
            items.append(candidate)
    return items, bool(payload.get("continue"))


def _words(text: str) -> list[str]:
    return re.findall(r"[^\W_]+", text.casefold())


def _relevance(
    query: set[str], title: str, kind: str
) -> tuple[int, int, int, int, int]:
    """Prefer a clearly named subject over a mention in an unrelated caption."""
    stem = re.sub(r"\.(?:jpe?g|png|webp)$", "", title, flags=re.I).replace("_", " ")
    words = _words(stem)
    extra = set(words) - query
    hints = (
        {"interior", "room", "inside", "indoor", "indoors"}
        if kind == "place"
        else {"isolated", "closeup", "cutout", "macro"}
    )
    # Keep paintings and places available, but don't lead with a town sign or
    # a museum catalogue entry when the user asks for an object of that name.
    incidental = {"map", "logo", "diagram", "poster", "painting", "engraving"}
    if kind == "object":
        incidental.update({"street", "st", "ave", "road", "station", "district"})
    archive = any(re.fullmatch(r"(?:wga|dp|inv)\d{4,}", w) for w in extra)
    contextual = bool(hints & extra) or (
        kind == "object" and re.search(r"\bclose[- ]up\b", stem, re.I) is not None
    )
    # In short English noun phrases the last word often names the subject
    # ("crochet pillow" vs "pillow talk"). Only use this as a tie breaker.
    meaningful = [w for w in words if not w.isdecimal()]
    return (
        len(query.intersection(words)),
        -int(bool(incidental & extra) or archive),
        int(contextual),
        -sum(w not in query for w in meaningful),
        int(kind == "object" and bool(meaningful) and meaningful[-1] in query),
    )


def _decode(data: bytes, mime: str, thumbnail: bool) -> _Media:
    # A header alone cannot establish that the image is complete. Re-encode
    # only pixels, stripping EXIF (including GPS), comments and embedded data.
    try:
        with Image.open(BytesIO(data), formats=["JPEG", "PNG", "WEBP"]) as image:
            if (
                Image.MIME.get(image.format or "") != mime
                or image.width * image.height > 16_000_000
                or getattr(image, "is_animated", False)
            ):
                raise ValueError("Unsupported image")
            image.verify()
        with Image.open(BytesIO(data), formats=["JPEG", "PNG", "WEBP"]) as image:
            size = 240 if thumbnail else 1600
            image.draft(None, (size, size))
            image.load()
            ImageOps.exif_transpose(image, in_place=True)
            image.thumbnail((size, size), Image.Resampling.LANCZOS)
            alpha = image.has_transparency_data
            pixels = image.convert("RGBA" if alpha else "RGB")
            pixels.info.clear()
            output = BytesIO()
            if alpha:
                pixels.save(output, "PNG")
                mime = "image/png"
            else:
                pixels.save(output, "JPEG", quality=90 if not thumbnail else 78)
                mime = "image/jpeg"
            if output.tell() > _LIMIT:
                raise ValueError("Image too large")
            return output.getvalue(), mime
    except (OSError, SyntaxError, Image.DecompressionBombError, OverflowError) as exc:
        raise ValueError("Invalid image") from exc


class AssociationEngine:
    """One bounded cache per process. Opaque IDs are never interpreted as URLs."""

    def __init__(self) -> None:
        self._session: aiohttp.ClientSession | None = None
        self._refs: OrderedDict[str, tuple[float, _Candidate]] = OrderedDict()
        self._pages: OrderedDict[tuple[str, str, int], ImagePage] = OrderedDict()
        self._media: OrderedDict[tuple[str, bool], _Media] = OrderedDict()
        self._locks: dict[str, asyncio.Lock] = {}
        self._slots = asyncio.Semaphore(3)
        self._decode_slot = asyncio.Semaphore(1)
        self._commons_search = asyncio.Lock()
        self._retry_after: dict[str, float] = {}
        self._sources = {
            "commons": (_COMMONS,),
            "openverse": (_OPENVERSE,),
        }.get(os.getenv("TRANSLATOR_IMAGE_SOURCE", ""), (_OPENVERSE, _COMMONS))
        self._closed = False

    async def suggest(self, word: str, meaning: str = "", pos: str = "") -> Suggestions:
        if self._closed:
            raise OSError("Association engine closed")
        word = word.strip()
        if not word or len(word) > 200 or len(meaning) > 1024 or len(pos) > 64:
            raise ValueError("Invalid word or meaning")
        return await asyncio.to_thread(_lookup, word, meaning.strip(), pos.strip())

    async def _fetch(self, url: str, params: dict[str, str] | None = None) -> _Media:
        is_search = url in (_OPENVERSE, _COMMONS)
        if not is_search and not _allowed(url, _MEDIA_HOSTS):
            raise ValueError("Untrusted image host")
        limit = 1 << 20 if is_search else _LIMIT
        host = urlsplit(url).netloc
        async with self._slots:
            if self._closed:
                raise OSError("Association engine closed")
            if self._retry_after.get(host, 0) > monotonic():
                raise OSError("Image provider cooling down")
            if self._session is None:
                self._session = aiohttp.ClientSession(
                    headers={
                        "User-Agent": "TranslatorMemory/1.0 (https://github.com/gorodtx/selection-translator)",
                        "Accept-Encoding": "identity",
                    },
                    timeout=aiohttp.ClientTimeout(total=6, connect=3),
                    cookie_jar=aiohttp.DummyCookieJar(),
                    auto_decompress=False,
                )
            try:
                async with self._session.get(
                    url, params=params, allow_redirects=False
                ) as response:
                    retry = response.headers.get("Retry-After")
                    if response.status == 429 or (
                        retry and (response.status == 503 or url == _COMMONS)
                    ):
                        self._retry_after[host] = max(
                            self._retry_after.get(host, 0),
                            monotonic() + _retry_delay(retry),
                        )
                    if response.status != 200:
                        raise OSError("Image provider unavailable")
                    mime = response.content_type
                    if mime not in (
                        {"application/json"}
                        if is_search
                        else {"image/jpeg", "image/png", "image/webp"}
                    ):
                        raise ValueError("Unsupported content type")
                    if (response.content_length or 0) > limit:
                        raise ValueError("Response too large")
                    data = bytearray()
                    async for chunk in response.content.iter_chunked(64 * 1024):
                        data.extend(chunk)
                        if len(data) > limit:
                            raise ValueError("Response too large")
                    return bytes(data), mime
            except (aiohttp.ClientError, TimeoutError) as exc:
                raise OSError("Image provider unavailable") from exc

    async def _search(self, provider: str, query: str, page: int) -> _Page:
        params = (
            {
                "q": query,
                "page": str(page),
                "page_size": str(_PAGE_SIZE),
                "license": "cc0,pdm,by,by-sa",
            }
            if provider == _OPENVERSE
            else {
                "action": "query",
                "format": "json",
                "formatversion": "2",
                "generator": "search",
                "gsrnamespace": "6",
                "gsrsearch": query,
                "gsrlimit": str(_PAGE_SIZE),
                "gsroffset": str((page - 1) * _PAGE_SIZE),
                "prop": "imageinfo",
                "iiprop": "url|mime|extmetadata",
                "iiurlwidth": "1280",
                "iiextmetadatafilter": "LicenseShortName|Artist|Restrictions",
            }
        )

        async def fetch_page() -> _Record:
            raw, _ = await self._fetch(provider, params)
            return _record(json.loads(raw))

        if provider == _COMMONS:
            # Serialize MediaWiki queries from both shelves. CirrusSearch can
            # report temporary overload in an otherwise valid HTTP 200 reply.
            # Queueing, backoff and the single retry share the original budget.
            async with asyncio.timeout(6), self._commons_search:
                payload = await fetch_page()
                code = _record(payload.get("error")).get("code")
                if (
                    code == "cirrussearch-too-busy-error"
                    and self._retry_after.get(urlsplit(provider).netloc, 0)
                    <= monotonic()
                ):
                    await asyncio.sleep(1)
                    payload = await fetch_page()
        else:
            payload = await fetch_page()
        if (
            "error" in payload
            or ("results" if provider == _OPENVERSE else "batchcomplete") not in payload
        ):
            raise OSError("Image provider unavailable")
        return (
            _openverse(payload, page) if provider == _OPENVERSE else _commons(payload)
        )

    def _expire(self) -> None:
        now = monotonic()
        for key, (expires, _) in list(self._refs.items()):
            if expires <= now or len(self._refs) > 240:
                del self._refs[key]
                self._locks.pop(key, None)
                self._media.pop((key, False), None)
                self._media.pop((key, True), None)

    async def _providers(self, query: str, page: int) -> list[_Page]:
        # A slow source must not hold an entire usable row hostage. Preserve
        # deterministic provider order when both are available, even on ties.
        tasks = [
            asyncio.create_task(self._search(url, query, page)) for url in self._sources
        ]
        try:
            done, pending = await asyncio.wait(
                tasks, return_when=asyncio.FIRST_COMPLETED
            )
            if pending:
                enough = any(
                    not t.cancelled()
                    and t.exception() is None
                    and len(t.result()[0]) >= 4
                    for t in done
                )
                await asyncio.wait(pending, timeout=0.2 if enough else None)
        finally:
            for task in tasks:
                if not task.done():
                    task.cancel()
            results = await asyncio.gather(*tasks, return_exceptions=True)
        return [r for r in results if not isinstance(r, BaseException)]

    async def images(
        self, query: str, kind: str = "object", page: int = 1
    ) -> ImagePage:
        query = " ".join(query.split())
        if (
            not query
            or len(query) > 200
            or kind not in {"object", "place"}
            or type(page) is not int
            or not 1 <= page <= 50
        ):
            raise ValueError("Invalid image search")
        if self._closed:
            raise OSError("Association engine closed")
        self._expire()
        key = (query.casefold(), kind, page)
        cached = self._pages.get(key)
        if cached is not None and all(
            item["id"] in self._refs for item in cached["items"]
        ):
            self._pages.move_to_end(key)
            return ImagePage(
                items=[item.copy() for item in cached["items"]], more=cached["more"]
            )
        pages = await self._providers(query, page)
        if self._closed:
            raise OSError("Association engine closed")
        if not pages:
            raise OSError("Image providers unavailable")
        tokens = set(_words(query))
        candidates = sorted(
            (item for items, _ in pages for item in items),
            key=lambda item: _relevance(tokens, item.title, kind),
            reverse=True,
        )
        seen: set[str] = set()
        items: list[ImageItem] = []
        for candidate in candidates:
            if candidate.source in seen or candidate.url in seen:
                continue
            seen.update((candidate.source, candidate.url))
            media_id = uuid4().hex
            self._refs[media_id] = (monotonic() + _TTL, candidate)
            items.append(
                ImageItem(
                    id=media_id,
                    title=candidate.title,
                    source=candidate.source,
                    license=candidate.license,
                    author=candidate.author,
                )
            )
        self._expire()
        result = ImagePage(
            items=items, more=page < 50 and any(more for _, more in pages)
        )
        if items:
            self._pages[key] = ImagePage(
                items=[item.copy() for item in items], more=result["more"]
            )
            self._pages.move_to_end(key)
            if len(self._pages) > 32:
                self._pages.popitem(last=False)
        return result

    async def media(self, media_id: str, thumbnail: bool = False) -> _Media:
        self._expire()
        if media_id not in self._refs:
            raise KeyError("Image expired. Search again.")
        # The preview and full-size requests frequently overlap. Validate the
        # original once and keep only sanitized bytes under the shared LRU cap.
        async with self._locks.setdefault(media_id, asyncio.Lock()):
            key = (media_id, thumbnail)
            self._expire()
            if media_id not in self._refs:
                raise KeyError("Image expired. Search again.")
            if key in self._media:
                self._media.move_to_end(key)
                return self._media[key]
            full = self._media.get((media_id, False))
            if full is None:
                candidate = self._refs[media_id][1]
                data, mime = await self._fetch(candidate.url)
                async with self._decode_slot:
                    full = await asyncio.to_thread(_decode, data, mime, False)
                self._remember(media_id, False, full)
            if not thumbnail:
                return full
            async with self._decode_slot:
                small = await asyncio.to_thread(_decode, *full, True)
            self._remember(media_id, True, small)
            return small

    def _remember(self, media_id: str, thumbnail: bool, result: _Media) -> None:
        self._expire()
        if media_id not in self._refs:
            raise KeyError("Image expired. Search again.")
        self._media[media_id, thumbnail] = result
        while (
            sum(len(value[0]) for value in self._media.values()) > 16 * 1024 * 1024
            or len(self._media) > 80
        ):
            self._media.popitem(last=False)

    async def close(self) -> None:
        self._closed = True
        self._media.clear()
        self._refs.clear()
        self._locks.clear()
        self._pages.clear()
        if self._session is not None:
            await self._session.close()
