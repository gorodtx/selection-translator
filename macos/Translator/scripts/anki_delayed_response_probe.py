"""Run the native delayed-response probe from an assembled popup-core and Anki package.

Usage: uv run --frozen python macos/Translator/scripts/anki_delayed_response_probe.py OUT_DIR
The probe uses a private Unix socket and the existing mock backend. No Anki daemon is used.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
from typing import cast
import uuid
import zlib

from mock_backend import Backend, Handler, Json, Server

SCRIPTS = Path(__file__).resolve().parent
WORD_A, WORD_B = "bank", "went"
CUSTOM_A, CUSTOM_B = WORD_B, "draft B value"


def _png(color: bytes) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        payload = kind + data
        return (
            struct.pack(">I", len(data))
            + payload
            + struct.pack(">I", zlib.crc32(payload))
        )

    header = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(b"\0" + color))
        + chunk(b"IEND", b"")
    )


class ProbeHandler(Handler):
    control: Path
    evidence: Path

    def _dispatch(self, client: socket.socket, line: bytes) -> None:
        request: Json = json.loads(line)
        if request.get("method") == "anki.apply_upsert":
            try:
                self._verify_apply(request)
            except (AssertionError, KeyError, OSError, TypeError) as exc:
                self.evidence.write_text(f"FAIL {exc}\n", encoding="utf-8")
                self._send(
                    client,
                    {
                        "id": request.get("id"),
                        "ok": False,
                        "error": {"code": "probe_error", "message": str(exc)},
                    },
                )
                return
        super()._dispatch(client, line)

    def _verify_apply(self, request: Json) -> None:
        # The base branch's legacy mock has no scoped session. The assembled mock does.
        session = getattr(self, "session", None)
        assert isinstance(session, Backend) and session is not self.backend, (
            "Apply did not use a scoped connection"
        )
        word = session.current
        assert word in (WORD_A, WORD_B), "Apply used the wrong lookup"
        label = "A" if word == WORD_A else "B"
        own, other = (CUSTOM_A, CUSTOM_B) if label == "A" else (CUSTOM_B, CUSTOM_A)
        params = cast(Json, request["params"])
        decision = cast(Json, params["decision"])
        selected = decision["selected_translations"]
        assert (
            isinstance(selected, list) and own in selected and other not in selected
        ), f"{label} transmitted values from the wrong draft"
        path_value = decision["image_path"]
        assert isinstance(path_value, str), f"{label} omitted the staged image"
        expected_path = (self.control / f"path-{label}").read_text(encoding="utf-8")
        image = Path(path_value)
        assert path_value == expected_path and image.parent.name.startswith(
            "translator-anki-"
        ), f"{label} transmitted the wrong staged path"
        expected = (self.control / f"{label}.png").read_bytes()
        assert image.read_bytes() == expected, f"{label} transmitted the wrong image"
        if label == "A":
            (self.control / "held-A").touch()
            deadline = time.monotonic() + 15
            while not (self.control / "release-A").exists():
                assert time.monotonic() < deadline, "Timed out waiting to release A"
                time.sleep(0.025)
            assert image.read_bytes() == expected, "A lost its image before the reply"
        (self.control / f"verified-{label}").touch()
        with self.evidence.open("a", encoding="utf-8") as evidence:
            evidence.write(
                f"PASS {label} word={word!r} custom={own!r} verified image bytes={len(expected)}\n"
            )


def _build(package: Path, output: Path) -> Path:
    source = SCRIPTS.parent
    shutil.copyfile(source / "Package.swift", package / "Package.swift")
    shutil.copytree(source / "Sources", package / "Sources")
    shutil.copytree(source / "Tests", package / "Tests")
    shutil.copyfile(
        SCRIPTS / "anki-delayed-response-probe.swift",
        package / "Sources/Translator/AnkiDelayedResponseProbe.swift",
    )
    with (output / "build.log").open("w", encoding="utf-8") as log:
        subprocess.run(
            [
                "swift",
                "build",
                "--product",
                "Translator",
                "--jobs",
                "1",
                "-Xswiftc",
                "-disable-batch-mode",
                "-Xswiftc",
                "-DANKI_DELAYED_RESPONSE_PROBE",
            ],
            cwd=package,
            stdout=log,
            stderr=subprocess.STDOUT,
            timeout=240,
            check=True,
        )
    return package / ".build/debug/Translator"


def _run(binary: Path, scratch: Path, output: Path) -> None:
    (scratch / "A.png").write_bytes(_png(b"\xff\0\0"))
    (scratch / "B.png").write_bytes(_png(b"\0\0\xff"))
    socket_path = scratch / "s"
    ProbeHandler.backend = Backend(fail_anki=False)
    ProbeHandler.control = scratch
    ProbeHandler.evidence = output / "transport.log"
    suite = f"org.translator.anki-delayed-probe-{uuid.uuid4()}"
    with Server(str(socket_path), ProbeHandler) as server:
        socket_path.chmod(0o600)
        serving = threading.Thread(target=server.serve_forever, daemon=True)
        serving.start()
        try:
            subprocess.run(
                ["defaults", "write", suite, "setupCompleted", "-bool", "true"],
                check=True,
            )
            subprocess.run(
                ["defaults", "write", suite, "hotKey", "-string", "none"], check=True
            )
            environment = {
                "PATH": os.environ.get("PATH", os.defpath),
                "TMPDIR": str(scratch),
                "TRANSLATOR_ANKI_PROBE_DIR": str(scratch),
                "TRANSLATOR_DEFAULTS_SUITE": suite,
                "TRANSLATOR_SOCKET_PATH": str(socket_path),
                "TRANSLATOR_DEBUG_TEXT": WORD_A,
                "TRANSLATOR_DEBUG_WINDOW": "anki",
            }
            with (output / "app.log").open("w", encoding="utf-8") as log:
                subprocess.run(
                    [str(binary)],
                    env=environment,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    timeout=35,
                    check=True,
                )
        finally:
            server.shutdown()
            serving.join(timeout=2)
            subprocess.run(
                ["defaults", "delete", suite], capture_output=True, check=False
            )
    print((output / "transport.log").read_text(encoding="utf-8"), end="")
    for line in (output / "app.log").read_text(encoding="utf-8").splitlines():
        if line.startswith("PASS "):
            print(line)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "output", type=Path, help="New directory for build, app, and transport logs"
    )
    args = parser.parse_args()
    output: Path = args.output.resolve()
    if not (SCRIPTS.parent / "Sources/Translator/TranslationModel.swift").is_file():
        parser.error(
            "assemble popup-core and the Anki content changes before running this probe"
        )
    output.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="anki-delay-", dir="/tmp") as temporary:
        scratch = Path(temporary)
        package = scratch / "Translator"
        package.mkdir()
        binary = _build(package, output)
        _run(binary, scratch, output)


if __name__ == "__main__":
    main()
