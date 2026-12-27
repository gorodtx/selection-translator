"""Exercise the debug Mac editor with a real, isolated bundled daemon and Commons."""

from __future__ import annotations

import argparse
import asyncio
import json
from pathlib import Path
import tempfile
from uuid import uuid4

from PIL import Image

from scripts.check_macos_bundle_runtime import request


async def stop(process: asyncio.subprocess.Process | None) -> None:
    if process is not None and process.returncode is None:
        process.terminate()
        try:
            await asyncio.wait_for(process.wait(), 8)
        except TimeoutError:
            process.kill()
            await process.wait()


async def run(bundle: Path, output: Path, appearance: str) -> None:
    client = (
        Path(__file__).resolve().parents[1] / "macos/Translator/.build/debug/Translator"
    )
    server = bundle.resolve() / "Contents/MacOS/TranslatorBackend"
    if not client.is_file() or not server.is_file():
        raise SystemExit("Build both the debug client and the local app bundle first")
    output = output.resolve()
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="tr-visual-") as name:
        root = Path(name)
        socket = root / "s"
        for folder in ("db", "Downloads", "home"):
            (root / folder).mkdir(mode=0o700)
        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "HOME": str(root / "home"),
            "TMPDIR": str(root),
            "TRANSLATOR_CONFIG_DIR": str(root / "cfg"),
            "TRANSLATOR_DB_DIR": str(root / "db"),
            "TRANSLATOR_RUNTIME_DIR": str(root),
            "TRANSLATOR_SOCKET_PATH": str(socket),
            "TRANSLATOR_LOG_DIR": str(root / "logs"),
            "TRANSLATOR_IMAGE_SOURCE": "commons",
            "ANKI_CONNECT_URL": "http://127.0.0.1:1",
            "PYTHONDONTWRITEBYTECODE": "1",
        }
        editor: asyncio.subprocess.Process | None = None
        daemon: asyncio.subprocess.Process | None = None
        with (
            (output / "daemon.log").open("wb") as backend,
            (output / "editor.log").open("wb") as log,
        ):
            try:
                daemon = await asyncio.create_subprocess_exec(
                    server, cwd=root, env=env, stdout=backend, stderr=backend
                )
                async with asyncio.timeout(30):
                    while not socket.is_socket():
                        if daemon.returncode is not None:
                            raise SystemExit("Private daemon exited before startup")
                        await asyncio.sleep(0.1)
                reader, writer = await asyncio.open_unix_connection(socket)
                try:
                    ping = await request(reader, writer, 1, "ping")
                    assert ping["pid"] == daemon.pid
                    editor = await asyncio.create_subprocess_exec(
                        client,
                        cwd=root,
                        env={
                            **env,
                            "TRANSLATOR_DEFAULTS_SUITE": "org.translator.memory.probe."
                            + uuid4().hex,
                            "TRANSLATOR_DEBUG_SNAPSHOT": str(output),
                            "TRANSLATOR_DEBUG_SNAPSHOT_SCENES": "memory",
                            "TRANSLATOR_DEBUG_APPEARANCE": appearance,
                            "TRANSLATOR_MEMORY_DOWNLOADS": str(root / "Downloads"),
                            "TRANSLATOR_MEMORY_LIVE_IMAGES": "1",
                        },
                        stdout=log,
                        stderr=log,
                    )
                    assert await asyncio.wait_for(editor.wait(), 105) == 0
                    await request(reader, writer, 2, "shutdown")
                    assert await asyncio.wait_for(daemon.wait(), 15) == 0
                finally:
                    writer.close()
                    await writer.wait_closed()
            finally:
                await stop(editor)
                await stop(daemon)
    lines = (output / "editor.log").read_text(errors="replace").splitlines()
    results = [
        line.partition("PROBE memory-live-")[2]
        for line in lines
        if "PROBE memory-live-" in line
    ]
    required = {"pair", "sources", "first-render", "swap", "reopen", "snapshot"}
    if set(results) != {name + " PASS" for name in required}:
        raise SystemExit(f"Unexpected editor results {results}")
    with Image.open(output / "scene.jpg") as image:
        assert image.size == (1600, 1200)
        image.verify()
    with Image.open(output / "editor.png") as screen:
        assert screen.width >= 450 and screen.height >= 480
        screen.verify()
    report = {
        "appearance": appearance,
        "source": "commons",
        "client": "debug",
        "backend": "bundled",
        "checks": results,
        "bytes": (output / "scene.jpg").stat().st_size,
        "timing": [
            line.partition("MEMORY_TIMING ")[2]
            for line in lines
            if "MEMORY_TIMING " in line
        ],
    }
    (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--appearance", choices=("light", "dark"), default="light")
    options = parser.parse_args()
    asyncio.run(run(options.app, options.output, options.appearance))
