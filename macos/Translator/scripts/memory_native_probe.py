"""Run the native memory editor against fixtures on a private socket."""

from __future__ import annotations

import argparse
import asyncio
import base64
from io import BytesIO
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
import uuid

import aiohttp
from PIL import Image, ImageChops, ImageCms, ImageStat

from mock_backend import Backend, Handler, Json, Server

ROOT = Path(__file__).resolve().parents[1]


class Fixture(Handler):
    images: dict[str, str]

    def _dispatch(self, client: socket.socket, line: bytes) -> None:
        request: Json = json.loads(line)
        method = request["method"]
        params = request["params"]
        assert isinstance(params, dict)
        if method == "associations.suggest":
            term = "cash" if params.get("meaning") == "банк" else "riverbank"
            result: Json = {
                "synonyms": [term],
                "related": [],
                "sounds": [],
                "actions": [],
            }
        elif method == "associations.images":
            query = str(params["query"])
            self.images[query] = self.images[
                "place" if params.get("kind") == "place" else "object"
            ]
            result = {
                "items": [
                    {
                        "id": query,
                        "title": query,
                        "source": "https://commons.wikimedia.org/wiki/File:Sample.png",
                        "author": "Fixture",
                        "license": "CC0",
                    }
                ],
                "more": False,
            }
        elif method == "associations.media":
            result = {
                "mime": "image/png",
                "data": self.images[str(params["media_id"])],
                "more": False,
            }
        else:
            super()._dispatch(client, line)
            return
        self._send(client, {"id": request["id"], "ok": True, "result": result})


async def chrome_download(profile: Path, downloads: Path, fixture: Path) -> None:
    command = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "--headless",
        "--no-first-run",
        "--disable-background-networking",
        "--user-data-dir=" + str(profile),
        "--remote-debugging-port=0",
        "about:blank",
    ]
    with subprocess.Popen(
        command, cwd=profile, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    ) as browser:
        try:
            async with asyncio.timeout(18), aiohttp.ClientSession() as session:
                marker = profile / "DevToolsActivePort"
                while not marker.exists() and browser.poll() is None:
                    await asyncio.sleep(0.05)
                port, path = marker.read_text(encoding="utf-8").splitlines()
                if not path.startswith("/devtools/browser/"):
                    raise ValueError("Invalid browser fixture session")
                async with session.ws_connect(
                    f"ws://127.0.0.1:{int(port)}{path}"
                ) as ws:

                    async def send(number: int, method: str, params: Json) -> Json:
                        await ws.send_json(
                            {"id": number, "method": method, "params": params}
                        )
                        while True:
                            reply: Json = await ws.receive_json()
                            if reply.get("id") == number:
                                result = reply.get("result")
                                if not isinstance(result, dict):
                                    raise RuntimeError("Browser fixture failed")
                                return result

                    await send(
                        1,
                        "Browser.setDownloadBehavior",
                        {
                            "behavior": "allow",
                            "downloadPath": str(downloads),
                            "eventsEnabled": True,
                        },
                    )
                    await send(2, "Target.createTarget", {"url": fixture.as_uri()})
                    while True:
                        event: Json = await ws.receive_json()
                        params = event.get("params")
                        if event.get(
                            "method"
                        ) == "Browser.downloadProgress" and isinstance(params, dict):
                            if params.get("state") == "completed":
                                break
                            if params.get("state") == "canceled":
                                raise RuntimeError(
                                    "Chrome canceled the fixture download"
                                )
        finally:
            browser.terminate()
            browser.wait(timeout=5)


def browser_download(browser: str, root: Path, appearance: str) -> None:
    """Only the disposable browser profile sees this local image fixture."""
    downloads = root / "Downloads"
    profile = root / f"{browser}-{appearance}"
    profile.mkdir()
    fixture = root / f"search-{appearance}.html"
    image = downloads / "fixture.bin"
    name = f"selected-{appearance}.png"
    fixture.write_text(
        '<input type="search" value="goose"><a id="image" download="'
        + name
        + '" href="data:image/png;base64,'
        + base64.b64encode(image.read_bytes()).decode()
        + '">Goose</a><script>document.getElementById("image").click()</script>',
        encoding="utf-8",
    )
    started = time.monotonic()
    if browser == "chrome":
        asyncio.run(chrome_download(profile, downloads, fixture))
    else:
        (profile / "user.js").write_text(
            'user_pref("browser.download.folderList", 2);\n'
            f'user_pref("browser.download.dir", {json.dumps(str(downloads))});\n'
            'user_pref("browser.download.useDownloadDir", true);\n',
            encoding="utf-8",
        )
        command = [
            "/Applications/Firefox.app/Contents/MacOS/firefox",
            "--headless",
            "--no-remote",
            "--profile",
            str(profile),
            "--screenshot",
            str(profile / "fixture.png"),
        ]
        subprocess.run(
            [*command, fixture.as_uri()],
            cwd=root,
            capture_output=True,
            timeout=20,
            check=True,
        )
    target = downloads / name
    deadline = time.monotonic() + 3
    while not target.exists() and time.monotonic() < deadline:
        time.sleep(0.1)
    print(f"{browser} {appearance} elapsed={time.monotonic() - started:.1f}s")
    if not target.exists() or target.read_bytes() != image.read_bytes():
        raise RuntimeError(f"{browser} did not complete the isolated fixture download")


def check_render(output: Path, appearance: str) -> None:
    """Compare the displayed fixture with its actual saved image, excluding window chrome."""
    with Image.open(output / f"memory-{appearance}.png") as screenshot:
        preview = screenshot.convert("RGB")
        if profile := screenshot.info.get("icc_profile"):
            converted = ImageCms.profileToProfile(
                preview,
                ImageCms.ImageCmsProfile(BytesIO(profile)),
                ImageCms.createProfile("sRGB"),
            )
            assert converted is not None
            preview = converted
        # The blue scene is above the first strip of thumbnails.
        upper = preview.crop((0, 0, preview.width, int(preview.height * 0.43)))
        red, _, blue = upper.split()
        mask = ImageChops.subtract(blue, red).point(
            lambda value: 255 if value > 150 else 0
        )
        bounds = mask.getbbox()
        if bounds is None:
            raise RuntimeError("The scene is missing from the preview")
        shown = upper.crop(bounds)
    with Image.open(output / f"render-{appearance}.jpg") as result:
        saved = result.convert("RGB").resize(shown.size, Image.Resampling.LANCZOS)
    error = max(ImageStat.Stat(ImageChops.difference(shown, saved)).mean)
    print(f"{appearance} preview vs saved mean channel error {error:.2f} / 255")
    if error > 6:
        raise RuntimeError("Saved image differs from the preview")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--browser", choices=("chrome", "firefox"))
    browser: str | None = parser.parse_args().browser
    output = ROOT / ".build" / ("memory-probe-" + uuid.uuid4().hex)
    output.mkdir(mode=0o700)
    binary = ROOT / ".build/debug/Translator"
    with tempfile.TemporaryDirectory(dir=ROOT / ".build", prefix="probe-") as workdir:
        root = Path(workdir)
        downloads = root / "Downloads"
        downloads.mkdir()
        images: dict[str, str] = {}
        for name, color in (("object", "red"), ("place", "blue"), ("fixture", "green")):
            file = downloads / (name + ".bin")
            Image.new("RGB", (192, 120), color).save(file, "PNG")
            images[name] = base64.b64encode(file.read_bytes()).decode("ascii")
        Fixture.images = images
        Fixture.backend = Backend(fail_anki=False)
        socket_path = root / "s"
        # A long worktree path can exceed the Darwin AF_UNIX address limit.
        original_dir = Path.cwd()
        os.chdir(root)
        with Server("s", Fixture) as server:
            socket_path.chmod(0o600)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                env = {
                    "PATH": os.environ.get("PATH", os.defpath),
                    "TMPDIR": str(root),
                    "TRANSLATOR_DEBUG_SNAPSHOT": str(output),
                    "TRANSLATOR_DEBUG_SNAPSHOT_SCENES": "memory",
                    "TRANSLATOR_DEFAULTS_SUITE": "org.translator.memory.probe."
                    + uuid.uuid4().hex,
                    "TRANSLATOR_SOCKET_PATH": "s",
                    "TRANSLATOR_MEMORY_DOWNLOADS": str(downloads),
                }
                if browser:
                    env["TRANSLATOR_MEMORY_BROWSER_PROBE"] = browser
                log_path = output / "native.log"
                with (
                    log_path.open("wb") as stream,
                    subprocess.Popen(
                        [str(binary)],
                        env=env,
                        stdout=subprocess.DEVNULL,
                        stderr=stream,
                    ) as app,
                ):
                    try:
                        if browser:
                            for appearance in ("light", "dark"):
                                marker = downloads / f"ready-{appearance}"
                                deadline = time.monotonic() + 45
                                while (
                                    not marker.exists()
                                    and app.poll() is None
                                    and time.monotonic() < deadline
                                ):
                                    time.sleep(0.05)
                                if not marker.exists():
                                    print(
                                        log_path.read_text(
                                            encoding="utf-8", errors="replace"
                                        )[-1400:]
                                    )
                                    raise RuntimeError(
                                        "The native editor did not start monitoring downloads"
                                    )
                                browser_download(browser, root, appearance)
                        app.wait(timeout=60)
                    finally:
                        if app.poll() is None:
                            app.kill()
                            app.wait()
                log = log_path.read_text(encoding="utf-8", errors="replace")
                lines = [
                    line
                    for line in log.splitlines()
                    if "PROBE memory-" in line or "[snapshot]" in line
                ]
                print("\n".join(lines))
                print(output)
                if (
                    app.returncode
                    or len([line for line in lines if " PASS" in line]) != 42
                    or any(" FAIL" in line for line in lines)
                ):
                    raise SystemExit(1)
                for appearance in ("light", "dark"):
                    check_render(output, appearance)
            finally:
                server.shutdown()
                thread.join(timeout=2)
                os.chdir(original_dir)


if __name__ == "__main__":
    main()
