from __future__ import annotations

import os
from pathlib import Path
import sys

import pytest

from desktop_app import config
from desktop_app.platform import paths
from translate_logic.infrastructure.language_base import locations


def _force_platform(monkeypatch: pytest.MonkeyPatch, platform: str) -> None:
    # Both modules use the same stdlib sys object; avoid private imported attributes.
    monkeypatch.setattr(sys, "platform", platform)


@pytest.fixture(autouse=True)
def clean_env(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    for name in (
        "TRANSLATOR_DB_DIR",
        "TRANSLATOR_CONFIG_DIR",
        "TRANSLATOR_RUNTIME_DIR",
        "TRANSLATOR_SOCKET_PATH",
        "TRANSLATOR_LOG_DIR",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_RUNTIME_DIR",
        "APPDATA",
        "LOCALAPPDATA",
    ):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setattr(Path, "home", classmethod(lambda _cls: tmp_path))


def test_macos_defaults_live_in_application_support(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    _force_platform(monkeypatch, "darwin")
    support = tmp_path / "Library" / "Application Support" / "Translator"

    assert paths.config_dir() == support
    assert paths.data_dir() == support
    assert paths.db_dir() == support / "db"
    assert paths.runtime_dir() == support / "run-app"
    assert paths.socket_path() == support / "run-app" / "backend.sock"
    assert paths.log_dir() == tmp_path / "Library" / "Logs" / "Translator"


def test_linux_defaults_keep_xdg_layout(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    _force_platform(monkeypatch, "linux")
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "cfg"))
    monkeypatch.setenv("XDG_DATA_HOME", str(tmp_path / "data"))
    monkeypatch.setenv("XDG_RUNTIME_DIR", str(tmp_path / "run"))

    assert paths.config_dir() == tmp_path / "cfg" / "translator"
    assert paths.data_dir() == tmp_path / "data" / "translator"
    assert paths.runtime_dir() == tmp_path / "run" / "translator"
    repo_default = locations.repo_offline_base_candidates()[0]
    assert paths.db_dir() == repo_default


def test_env_overrides_win_on_every_platform(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    _force_platform(monkeypatch, "darwin")
    monkeypatch.setenv("TRANSLATOR_CONFIG_DIR", str(tmp_path / "custom-cfg"))
    monkeypatch.setenv("TRANSLATOR_DB_DIR", str(tmp_path / "custom-db"))
    monkeypatch.setenv("TRANSLATOR_SOCKET_PATH", str(tmp_path / "s.sock"))
    monkeypatch.setenv("TRANSLATOR_LOG_DIR", str(tmp_path / "logs"))

    assert paths.config_dir() == tmp_path / "custom-cfg"
    assert paths.db_dir() == tmp_path / "custom-db"
    assert paths.socket_path() == tmp_path / "s.sock"
    assert paths.log_dir() == tmp_path / "logs"


def test_offline_base_resolution_prefers_existing_override_file(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    _force_platform(monkeypatch, "darwin")
    override_dir = tmp_path / "override"
    override_dir.mkdir()
    (override_dir / "primary.sqlite3").write_bytes(b"x")
    monkeypatch.setenv("TRANSLATOR_DB_DIR", str(override_dir))

    assert locations.resolve_offline_base_file("primary.sqlite3") == (
        override_dir / "primary.sqlite3"
    )
    # Missing files fall back to the default directory instead of the repo tree.
    assert locations.resolve_offline_base_file("missing.sqlite3") == (
        override_dir / "missing.sqlite3"
    )


def test_an_explicit_db_dir_is_the_only_candidate(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """Every other override in this project is a directive; so is this one.

    Treating it as a hint let the installer decide what to download from the
    override while the runtime read the bases from somewhere else and reported
    success for a directory that was empty.
    """
    _force_platform(monkeypatch, "darwin")
    monkeypatch.setenv("TRANSLATOR_DB_DIR", str(tmp_path / "db"))

    assert locations.offline_base_dir_candidates() == (tmp_path / "db",)
    # Even for a file that is not there: no silent fall-through to another store.
    assert locations.resolve_offline_base_file("primary.sqlite3") == (
        tmp_path / "db" / "primary.sqlite3"
    )


def test_without_an_override_the_chain_falls_through_per_file(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    _force_platform(monkeypatch, "darwin")
    monkeypatch.delenv("TRANSLATOR_DB_DIR", raising=False)

    candidates = locations.offline_base_dir_candidates()

    assert (
        candidates[0]
        == tmp_path / "Library" / "Application Support" / "Translator" / "db"
    )
    assert candidates[1:] == locations.repo_offline_base_candidates()
    assert len(candidates) == len(set(candidates))
    assert len(candidates) == len(set(candidates))


def test_config_path_uses_platform_dir_on_macos(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    from desktop_app import config as config_module

    _force_platform(monkeypatch, "darwin")
    monkeypatch.setattr(config_module, "is_macos", lambda: True)

    expected = (
        tmp_path
        / "Library"
        / "Application Support"
        / "Translator"
        / "desktop_config.json"
    )
    assert config_module.config_path() == expected


def test_user_config_home_windows_appdata(monkeypatch) -> None:
    monkeypatch.setattr(paths.sys, "platform", "win32")
    monkeypatch.setenv("APPDATA", r"C:\Users\den\AppData\Roaming")

    resolved = paths.user_config_home()

    assert resolved == Path(r"C:\Users\den\AppData\Roaming")


def test_runtime_state_home_windows_localappdata(monkeypatch) -> None:
    monkeypatch.setattr(paths.sys, "platform", "win32")
    monkeypatch.setenv("LOCALAPPDATA", r"C:\Users\den\AppData\Local")

    resolved = paths.runtime_state_home("translator-dev")

    assert resolved == Path(r"C:\Users\den\AppData\Local") / "translator-dev"


def test_config_path_windows_appdata(monkeypatch) -> None:
    monkeypatch.setattr(config.sys, "platform", "win32")
    monkeypatch.setenv("APPDATA", r"C:\Users\den\AppData\Roaming")

    resolved = config.config_path()

    assert (
        resolved
        == Path(r"C:\Users\den\AppData\Roaming") / "translator" / "desktop_config.json"
    )


def test_config_path_linux_prefers_newer_xdg_file(monkeypatch, tmp_path) -> None:
    monkeypatch.setattr(config.sys, "platform", "linux")
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    xdg_home = tmp_path / "xdg"
    monkeypatch.setenv("XDG_CONFIG_HOME", str(xdg_home))

    default_path = home / ".config" / "translator" / "desktop_config.json"
    xdg_path = xdg_home / "translator" / "desktop_config.json"
    default_path.parent.mkdir(parents=True, exist_ok=True)
    xdg_path.parent.mkdir(parents=True, exist_ok=True)
    default_path.write_text("{}", encoding="utf-8")
    xdg_path.write_text('{"languages":{}}', encoding="utf-8")
    os.utime(default_path, (10, 10))
    os.utime(xdg_path, (20, 20))

    resolved = config.config_path()

    assert resolved == xdg_path
