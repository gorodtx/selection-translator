"""Real native transport against explicitly synthetic, isolated UDS responders."""

from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable
import json
import socket as socket_module
from pathlib import Path
import subprocess
import sys
import time
from typing import cast
import uuid

import pytest

REPO = Path(__file__).resolve().parents[1]
PACKAGE = REPO / "macos/Translator"
pytestmark = pytest.mark.skipif(
    sys.platform != "darwin", reason="Darwin native transport"
)

HARNESS = r"""
import Foundation
import TranslatorCore

@MainActor final class Observation {
    var connected = false
    var failure: String? = nil
    var events: [String] = []
}

@main struct Harness {
    @MainActor static func main() async {
        let arguments = CommandLine.arguments
        let timeoutWrite = arguments.contains("--timeout-write")
        let timeoutReply = arguments.contains("--timeout-reply")
        let client = IPCClient(socketPath: arguments[1], windowSession: arguments.contains("--window"),
                               requestTimeout: timeoutWrite || timeoutReply ? 0.18 : 30)
        let observed = Observation()
        client.onStateChange = { state in
            if state == .connected { observed.connected = true }
            if case let .failed(message) = state { observed.failure = message }
        }
        client.onEvent = { observed.events.append($0.name) }
        client.start()
        let deadline = Date().addingTimeInterval(4)
        var handshakeMS = 0.0
        if arguments.contains("--restart-handshake") {
            let marker = arguments[1] + ".writing"
            while !FileManager.default.fileExists(atPath: marker), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let start = DispatchTime.now()
            client.stop()
            client.start()
            while !client.isConnected, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
            handshakeMS = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        }
        while !observed.connected && observed.failure == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        var closeMS = 0.0
        var oldFailures = 0
        if CommandLine.arguments.contains("--backpressure") {
            let first = Task.detached {
                try await client.send("blocked", params: ["text": String(repeating: "x", count: 800_000)])
            }
            let marker = CommandLine.arguments[1] + ".writing"
            while !FileManager.default.fileExists(atPath: marker), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let second = Task.detached { try await client.send("queued") }
            try? await Task.sleep(for: .milliseconds(40))
            let start = DispatchTime.now()
            client.stop()
            closeMS = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            client.start()
            for request in [first, second] {
                do { _ = try await request.value } catch { oldFailures += 1 }
            }
            while !client.isConnected, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        }
        var timedOut = false
        if timeoutWrite || timeoutReply {
            do {
                if timeoutWrite {
                    _ = try await client.send("blocked", params: ["text": String(repeating: "x", count: 800_000)])
                } else {
                    _ = try await client.send("unanswered")
                }
            } catch let error as IPCError {
                timedOut = error.code == "timeout"
            } catch {}
        }
        if timeoutWrite {
            let marker = arguments[1] + ".reconnected"
            while !FileManager.default.fileExists(atPath: marker) || !client.isConnected {
                if Date() >= deadline { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        var sent = false
        do { _ = try await client.send("settings.get"); sent = true } catch {}
        try? await Task.sleep(for: .milliseconds(100))
        let connected = client.isConnected
        client.stop()
        let values: [String: Any] = ["connected": connected, "ever_connected": observed.connected,
                                    "request_sent": sent, "events": observed.events, "handshake_ms": handshakeMS, "timed_out": timedOut,
                                    "failure": observed.failure ?? "", "close_ms": closeMS, "old_failures": oldFailures]
        print(String(data: try! JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), encoding: .utf8)!)
    }
}
"""


@pytest.fixture(scope="module")
def client_harness(tmp_path_factory: pytest.TempPathFactory) -> Path:
    subprocess.run(
        [
            "swift",
            "build",
            "-c",
            "release",
            "--package-path",
            str(PACKAGE),
            "--target",
            "TranslatorCore",
            "--jobs",
            "1",
            "-Xswiftc",
            "-disable-batch-mode",
            "-Xswiftc",
            "-no-whole-module-optimization",
        ],
        check=True,
        capture_output=True,
    )
    build = PACKAGE / ".build/release"
    objects = sorted((build / "TranslatorCore.build").glob("*.o"))
    assert objects and (build / "Modules/TranslatorCore.swiftmodule").exists()
    root = tmp_path_factory.mktemp("native-ipc")
    source = root / "Harness.swift"
    source.write_text(HARNESS)
    binary = root / "Harness"
    subprocess.run(
        [
            "swiftc",
            "-parse-as-library",
            "-I",
            str(build / "Modules"),
            str(PACKAGE / "Sources/Translator/IPCClient.swift"),
            str(source),
            *map(str, objects),
            "-o",
            str(binary),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return binary


def frame(value: dict[str, object]) -> bytes:
    return (json.dumps(value) + "\n").encode()


async def exercise(
    harness: Path,
    response: Callable[[asyncio.StreamWriter, object], Awaitable[None]],
    *,
    window_session: bool = False,
    backpressure: bool = False,
    restart_handshake: bool = False,
    timeout_write: bool = False,
    timeout_reply: bool = False,
) -> tuple[dict[str, object], list[str], float]:
    socket = Path("/tmp/tr-client-" + uuid.uuid4().hex[:12] + ".sock")
    methods: list[str] = []
    tasks: list[asyncio.Task[None]] = []
    reconnected = asyncio.Event()

    async def connected(
        reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        task = asyncio.current_task()
        assert task is not None
        first_connection = not tasks
        tasks.append(task)
        transport = writer.transport
        assert isinstance(transport, asyncio.Transport)
        if timeout_write and first_connection:
            peer_socket = writer.get_extra_info("socket")
            peer_socket.setsockopt(
                socket_module.SOL_SOCKET, socket_module.SO_RCVBUF, 8192
            )
        try:
            raw = await reader.readline()
            request = cast(dict[str, object], json.loads(raw))
            expected = {"identity_only": True}
            if window_session:
                expected["window_session"] = True
            assert request["params"] == expected
            methods.append(str(request["method"]))
            if restart_handshake and first_connection:
                socket.with_suffix(".sock.writing").touch()
                await reader.read()
                return
            await response(writer, request["id"])
            if timeout_write and first_connection:
                # Keep the writer under backpressure until its timeout closes the
                # first socket and the replacement has actually handshaken.
                first_byte = await reader.readexactly(1)
                transport.pause_reading()
                await asyncio.wait_for(reconnected.wait(), 5)
                transport.resume_reading()
                remainder = first_byte + await reader.read()
                assert b"\n" not in remainder, (
                    "first socket received a complete command"
                )
                methods.append("partial_eof")
                return
            if timeout_write:
                reconnected.set()
                socket.with_suffix(".sock.reconnected").touch()
            if backpressure and first_connection:
                # The reader stays open with a full receive buffer, as an unresponsive
                # backend would. The client must still close and reconnect immediately.
                await reader.readexactly(1)
                transport.pause_reading()
                socket.with_suffix(".sock.writing").touch()
                await asyncio.Future[None]()
            while raw := await reader.readline():
                request = cast(dict[str, object], json.loads(raw))
                methods.append(str(request["method"]))
                # Longer than the handshake recv timeout: normal reads must be blocking.
                if timeout_reply and request["method"] == "unanswered":
                    continue
                if not timeout_write and not timeout_reply:
                    await asyncio.sleep(1.2)
                writer.write(frame({"id": request["id"], "ok": True, "result": {}}))
                await writer.drain()
        except (ConnectionError, BrokenPipeError):
            pass
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except ConnectionError:
                pass

    server = await asyncio.start_unix_server(
        connected, path=socket, limit=16 * 1024 if timeout_write else 64 * 1024
    )
    started = time.monotonic()
    process: asyncio.subprocess.Process | None = None
    try:
        process = await asyncio.create_subprocess_exec(
            str(harness),
            str(socket),
            *(["--window"] if window_session else []),
            *(["--backpressure"] if backpressure else []),
            *(["--restart-handshake"] if restart_handshake else []),
            *(["--timeout-write"] if timeout_write else []),
            *(["--timeout-reply"] if timeout_reply else []),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        stdout, stderr = await asyncio.wait_for(process.communicate(), timeout=10)
        assert process.returncode == 0, stderr.decode()
        decoded: object = json.loads(stdout)
        assert isinstance(decoded, dict)
        return cast(dict[str, object], decoded), methods, time.monotonic() - started
    finally:
        if process is not None and process.returncode is None:
            process.terminate()
            try:
                await asyncio.wait_for(process.wait(), timeout=3)
            except TimeoutError:
                process.kill()
                await process.wait()
        server.close()
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await server.wait_closed()
        socket.unlink(missing_ok=True)
        socket.with_suffix(".sock.writing").unlink(missing_ok=True)
        socket.with_suffix(".sock.reconnected").unlink(missing_ok=True)


@pytest.mark.parametrize(
    "scenario", ["backpressure", "handshake", "timeout", "timeout-reply"]
)
def test_stalled_writer_or_handshake_never_replays_commands(
    client_harness: Path, scenario: str
) -> None:
    async def accept(writer: asyncio.StreamWriter, ident: object) -> None:
        writer.write(
            frame(
                {
                    "id": ident,
                    "ok": True,
                    "result": {
                        "protocol": 1,
                        "pid": 42,
                        "capabilities": {"history_persistence": True},
                    },
                }
            )
        )
        await writer.drain()

    result, methods, _ = asyncio.run(
        exercise(
            client_harness,
            accept,
            backpressure=scenario == "backpressure",
            restart_handshake=scenario == "handshake",
            timeout_write=scenario == "timeout",
            timeout_reply=scenario == "timeout-reply",
        )
    )
    assert result["request_sent"] is True and result["failure"] == "", (result, methods)
    if scenario == "timeout-reply":
        assert result["timed_out"] is True
        assert methods == ["ping", "unanswered", "settings.get"]
        return
    if scenario == "backpressure":
        assert result["old_failures"] == 2
        assert float(str(result["close_ms"])) < 500
    elif scenario == "handshake":
        assert float(str(result["handshake_ms"])) < 750
    else:
        assert result["timed_out"] is True and methods.count("partial_eof") == 1
    assert [name for name in methods if name != "partial_eof"] == [
        "ping",
        "ping",
        "settings.get",
    ]


@pytest.mark.parametrize("window_session", [False, True])
def test_handshake_routes_pre_ack_events_and_preserves_partial_events(
    client_harness: Path,
    window_session: bool,
) -> None:
    async def response(writer: asyncio.StreamWriter, ident: object) -> None:
        partial = frame({"event": "fixture.partial", "payload": {}})
        writer.write(
            frame({"event": "fixture.before", "payload": {}})
            + frame(
                {
                    "id": ident,
                    "ok": True,
                    "result": {
                        "protocol": 1,
                        "pid": 123,
                        "capabilities": {
                            "history_persistence": True,
                            "window_session": True,
                        },
                    },
                }
            )
            + frame({"event": "fixture.after", "payload": {}})
            + partial[:8]
        )
        await writer.drain()
        await asyncio.sleep(0.05)
        writer.write(partial[8:])
        await writer.drain()

    result, methods, elapsed = asyncio.run(
        exercise(client_harness, response, window_session=window_session)
    )
    assert result["connected"] is True and result["ever_connected"] is True
    assert result["request_sent"] is True and methods == ["ping", "settings.get"]
    expected = ["fixture.after", "fixture.partial"]
    if not window_session:
        expected.insert(0, "fixture.before")
    assert result["events"] == expected
    assert elapsed >= 1.2


@pytest.mark.parametrize(
    "capabilities", [None, {"history_persistence": False}, {"history_persistence": 1}]
)
def test_incompatible_listener_never_connects_or_receives_app_requests(
    client_harness: Path,
    capabilities: dict[str, object] | None,
) -> None:
    async def response(writer: asyncio.StreamWriter, ident: object) -> None:
        ping: dict[str, object] = {"protocol": 1, "pid": 123}
        if capabilities is not None:
            ping["capabilities"] = capabilities
        writer.write(
            frame({"event": "fixture.untrusted", "payload": {}})
            + frame({"id": ident, "ok": True, "result": ping})
        )
        await writer.drain()

    result, methods, _ = asyncio.run(exercise(client_harness, response))
    assert result["connected"] is False and result["ever_connected"] is False
    assert result["request_sent"] is False and methods == ["ping"]
    assert result["events"] == []
    assert "incompatible" in str(result["failure"])


@pytest.mark.parametrize("scenario", ["timeout", "oversized", "too-many-events"])
def test_handshake_is_bounded_and_does_not_expose_unverified_events(
    client_harness: Path,
    scenario: str,
) -> None:
    async def response(writer: asyncio.StreamWriter, ident: object) -> None:
        if scenario == "timeout":
            await asyncio.sleep(5)
        elif scenario == "oversized":
            writer.write(
                frame({"event": "fixture.large", "payload": {"text": "x" * 300_000}})
            )
            await writer.drain()
        else:
            writer.write(frame({"event": "fixture.many", "payload": {}}) * 1025)
            await writer.drain()

    result, methods, elapsed = asyncio.run(exercise(client_harness, response))
    assert result["ever_connected"] is False and result["request_sent"] is False
    assert result["events"] == [] and methods == ["ping"]
    assert elapsed < 5
