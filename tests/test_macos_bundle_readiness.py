"""Проверки подключения к изолированному серверу из образа приложения."""

import asyncio
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

import pytest

from scripts.check_macos_bundle_runtime import connect_backend

pytestmark = pytest.mark.skipif(
    not hasattr(asyncio, "open_unix_connection"), reason="Requires Unix sockets"
)


def test_probe_waits_for_listen_after_socket_appears(tmp_path: Path) -> None:
    child = Mock(spec=asyncio.subprocess.Process, returncode=None)
    connection = (Mock(spec=asyncio.StreamReader), Mock(spec=asyncio.StreamWriter))
    connect = AsyncMock(
        side_effect=[FileNotFoundError(), ConnectionRefusedError(), connection]
    )
    socket = tmp_path / "backend.sock"
    with patch.object(asyncio, "open_unix_connection", connect):
        assert asyncio.run(connect_backend(socket, child)) == connection
    assert connect.await_count == 3
    connect.assert_awaited_with(socket, limit=1024 * 1024)


def test_probe_stops_if_the_process_exits(tmp_path: Path) -> None:
    child = Mock(spec=asyncio.subprocess.Process, returncode=17)
    with patch.object(asyncio, "open_unix_connection") as connect:
        with pytest.raises(AssertionError, match="launcher exited early: 17"):
            asyncio.run(connect_backend(tmp_path / "backend.sock", child))
        connect.assert_not_called()


def test_probe_does_not_retry_permission_errors(tmp_path: Path) -> None:
    child = Mock(spec=asyncio.subprocess.Process, returncode=None)
    with patch.object(
        asyncio, "open_unix_connection", side_effect=PermissionError
    ) as connect:
        with pytest.raises(PermissionError):
            asyncio.run(connect_backend(tmp_path / "backend.sock", child))
        connect.assert_awaited_once()
