"""Check both bundled launchers from an isolated cwd containing a poison package."""

from __future__ import annotations

import argparse
import asyncio
from base64 import b64decode
from io import BytesIO
import json
from pathlib import Path
import tempfile
from time import monotonic
from typing import cast

from PIL import Image


def object_map(value: object) -> dict[str, object]:
    if not isinstance(value, dict):
        raise AssertionError("expected a JSON object")
    return cast(dict[str, object], value)


async def connect_backend(
    socket: Path, process: asyncio.subprocess.Process
) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    """Wait for the owned daemon to accept connections on its private socket."""
    async with asyncio.timeout(30):
        while True:
            if process.returncode is not None:
                raise AssertionError(f"launcher exited early: {process.returncode}")
            try:
                return await asyncio.open_unix_connection(socket, limit=1024 * 1024)
            except (FileNotFoundError, ConnectionRefusedError):
                # bind() creates the socket file before listen() is ready.
                await asyncio.sleep(0.1)


async def request(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    number: int,
    method: str,
    params: dict[str, str | int | bool] | None = None,
) -> dict[str, object]:
    message = {"id": number, "method": method, "params": params or {}}
    writer.write((json.dumps(message) + "\n").encode())
    await writer.drain()
    async with asyncio.timeout(10):
        for _ in range(1024):
            line = await reader.readline()
            if not line:
                raise AssertionError("backend closed before its reply")
            reply = object_map(json.loads(line))
            if reply.get("id") == number:
                if reply.get("ok") is not True:
                    raise RuntimeError(f"backend refused {method}")
                return object_map(reply["result"])
    raise AssertionError("backend event stream did not reach its reply")


async def check_live_search(
    reader: asyncio.StreamReader, writer: asyncio.StreamWriter, *, place: bool
) -> dict[str, object]:
    """Fetch real results via the bundle. This is deliberately separate from CI."""
    query = "cafe interior" if place else "goose"
    started = monotonic()
    request_id = 1000 if place else 100
    page = await request(
        reader,
        writer,
        request_id,
        "associations.images",
        {"query": query, "kind": "place" if place else "object", "page": 1},
    )
    items = page["items"]
    assert isinstance(items, list) and items, f"no results for {query}"
    result: dict[str, object] = {
        "query": query,
        "matches": len(items),
        "search_ms": round((monotonic() - started) * 1000),
    }
    for candidate in items[:4]:
        item = object_map(candidate)
        media_id = item["id"]
        assert isinstance(media_id, str) and item["license"] and item["source"]
        try:
            for thumbnail in (True, False):
                data = bytearray()
                chunks = 0
                while True:
                    request_id += 1
                    reply = await request(
                        reader,
                        writer,
                        request_id,
                        "associations.media",
                        {
                            "media_id": media_id,
                            "thumbnail": thumbnail,
                            "offset": len(data),
                        },
                    )
                    payload = reply["data"]
                    assert isinstance(payload, str) and payload
                    data.extend(b64decode(payload, validate=True))
                    chunks += 1
                    assert len(data) <= 5 * 1024 * 1024 and chunks <= 10
                    if reply["more"] is False:
                        break
                with Image.open(BytesIO(data), formats=["JPEG", "PNG"]) as image:
                    assert Image.MIME[image.format or ""] == reply["mime"]
                    assert max(image.size) <= (240 if thumbnail else 1600)
                    image.verify()
                    result["preview" if thumbnail else "full"] = {
                        "pixels": list(image.size),
                        "bytes": len(data),
                        "chunks": chunks,
                        "elapsed_ms": round((monotonic() - started) * 1000),
                    }
        except RuntimeError:
            # Dead remote references must not hide a second usable result.
            continue
        result.update(source=item["source"], license=item["license"])
        return result
    raise AssertionError(f"no decodable media for {query}")


async def check_launcher(
    app: Path, name: str, report: Path, *, live_images: bool = False
) -> dict[str, object]:
    executable = app / (
        "Contents/MacOS/TranslatorBackend"
        if name == "native"
        else "Contents/Resources/bin/run-backend"
    )
    result: dict[str, object] = {"launcher": name, "executable": str(executable)}
    process: asyncio.subprocess.Process | None = None
    writer: asyncio.StreamWriter | None = None
    with tempfile.TemporaryDirectory(prefix="tr-bundle-", dir="/tmp") as temporary:
        root = Path(temporary)
        poison = root / "cwd/desktop_app"
        poison.mkdir(parents=True)
        marker = root / "poison-imported"
        (poison / "__init__.py").write_text(
            "from pathlib import Path\n"
            f"Path({str(marker)!r}).write_text('cwd package imported')\n"
            "raise RuntimeError('poisoned cwd package imported')\n"
        )
        socket = root / "run/backend.sock"
        (root / "db").mkdir()
        socket.parent.mkdir()
        environment = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "TRANSLATOR_CONFIG_DIR": str(root / "cfg"),
            "TRANSLATOR_DB_DIR": str(root / "db"),
            "TRANSLATOR_RUNTIME_DIR": str(socket.parent),
            "TRANSLATOR_SOCKET_PATH": str(socket),
            "TRANSLATOR_LOG_DIR": str(root / "logs"),
            "ANKI_CONNECT_URL": "http://127.0.0.1:1",
            "PYTHONDONTWRITEBYTECODE": "1",
        }
        if live_images:
            # Keep the optional live smoke within a single public provider.
            environment["TRANSLATOR_IMAGE_SOURCE"] = "commons"
            result["image_provider"] = "commons"
        log_path = report.with_name(report.stem + "-" + name + ".log")
        result.update(
            cwd=str(poison.parent), log=str(log_path), minimal_path=environment["PATH"]
        )
        with log_path.open("wb") as log:
            try:
                process = await asyncio.create_subprocess_exec(
                    str(executable),
                    "--log-level",
                    "INFO",
                    cwd=poison.parent,
                    env=environment,
                    stdout=log,
                    stderr=log,
                )
                result["pid"] = process.pid
                reader, writer = await connect_backend(socket, process)
                ping = await request(reader, writer, 1, "ping")
                result["ping"] = ping
                assert ping["pid"] == process.pid
                assert ping["protocol"] == 1
                assert object_map(ping["capabilities"])["history_persistence"] is True
                db = object_map(ping["db"])
                assert all(
                    db[key] is False for key in ("primary", "fallback", "definitions")
                )
                assert all(
                    value is None for value in object_map(db["sources"]).values()
                )
                assert db["pending_bytes"] == 1_896_546_304
                bank = await request(
                    reader,
                    writer,
                    2,
                    "associations.suggest",
                    {"word": "bank", "meaning": "берег", "pos": "noun"},
                )
                synonyms = bank["synonyms"]
                assert isinstance(synonyms, list) and "riverbank" in synonyms
                pillow = await request(
                    reader,
                    writer,
                    3,
                    "associations.suggest",
                    {"word": "pillow", "meaning": "подушка"},
                )
                sounds = pillow["sounds"]
                assert isinstance(sounds, list) and "пила" in sounds
                result["offline_associations"] = True
                if live_images:
                    result["live_images"] = [
                        await check_live_search(reader, writer, place=place)
                        for place in (False, True)
                    ]
                assert not marker.exists(), "launcher imported the poisoned cwd package"
                await request(reader, writer, 4, "shutdown")
                assert await asyncio.wait_for(process.wait(), 15) == 0
                assert not socket.exists()
                result["result"] = "PASS"
            except Exception as error:
                result["result"] = "FAIL"
                result["error"] = str(error)
            finally:
                if writer is not None:
                    writer.close()
                    try:
                        await writer.wait_closed()
                    except ConnectionError:
                        pass
                if process is not None and process.returncode is None:
                    process.terminate()
                    try:
                        await asyncio.wait_for(process.wait(), 10)
                    except TimeoutError:
                        process.kill()
                        await process.wait()
                result["exit"] = process.returncode if process is not None else None
                result["poison_imported"] = marker.exists()
                result["owned_process_stopped"] = (
                    process is None or process.returncode is not None
                )
                result["socket_removed"] = not socket.exists()
    result["owned_profile_removed"] = not root.exists()
    return result


async def check(app: Path, report: Path, *, live_images: bool = False) -> int:
    app = app.resolve(strict=True)
    report.parent.mkdir(parents=True, exist_ok=True)
    manifest = object_map(
        json.loads((app / "Contents/Resources/build-info.json").read_text())
    )
    results = [
        await check_launcher(app, name, report, live_images=live_images)
        for name in ("native", "shell")
    ]
    verify = await asyncio.create_subprocess_exec(
        "/usr/bin/codesign",
        "--verify",
        "--deep",
        "--strict",
        str(app),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    _, seal_error = await verify.communicate()
    output = {
        "artifact": manifest,
        "scope": "реальные embedded launchers; poisoned cwd; минимальный PATH; пустой isolated DB",
        "launchers": results,
        "seal_after_exit": verify.returncode,
        "seal_error": seal_error.decode(),
    }
    report.write_text(json.dumps(output, ensure_ascii=False, indent=2) + "\n")
    passed = verify.returncode == 0 and all(
        item["result"] == "PASS" for item in results
    )
    print(f"bundle launchers: {'PASS' if passed else 'FAIL'}; report: {report}")
    return 0 if passed else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument(
        "--live-images",
        action="store_true",
        help="Also search Wikimedia Commons for goose and cafe interior",
    )
    arguments = parser.parse_args()
    return asyncio.run(
        check(arguments.app, arguments.report, live_images=arguments.live_images)
    )


if __name__ == "__main__":
    raise SystemExit(main())
