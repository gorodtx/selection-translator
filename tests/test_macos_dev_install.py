from __future__ import annotations

from pathlib import Path
import shutil
import socket
import sys
import tempfile

import pytest

from scripts import macos_dev_install as installer

pytestmark = pytest.mark.skipif(sys.platform != "darwin", reason="Darwin bundle swap")


def bundle(path: Path, revision: str) -> Path:
    path.mkdir(parents=True)
    (path / "revision").write_text(revision)
    return path


def revision(path: Path) -> str:
    return (path / "revision").read_text()


@pytest.fixture(autouse=True)
def stub_bundle_checks(monkeypatch: pytest.MonkeyPatch) -> None:
    # Bundle construction, code signing and both launchers are covered by the full
    # staging smoke test. Keep real directory copies and Darwin atomic renames here.
    monkeypatch.setattr(installer, "verify_bundle", revision)
    monkeypatch.setattr(installer, "copy_bundle", shutil.copytree)
    monkeypatch.setattr(installer, "require_runtime", lambda _app, _work: None)
    monkeypatch.setattr(
        installer,
        "signing_identity_changed",
        lambda old, new: revision(old) != revision(new),
    )


def test_staged_update_and_rollback_preserve_profile(tmp_path: Path) -> None:
    target = tmp_path / installer.BUNDLE_NAME
    previous = tmp_path / ".translator-dev-install/previous.app"
    profile = tmp_path / "profile"
    profile.mkdir()
    records = {
        "history.json": b"history",
        "settings.json": b"settings",
        "offline.sqlite3": b"db",
    }
    for filename, data in records.items():
        (profile / filename).write_bytes(data)

    first = bundle(tmp_path / "build-1/Translator.app", "1")
    second = bundle(tmp_path / "build-2/Translator.app", "2")
    installer.run("install", tmp_path, first, live=False)
    assert revision(target) == "1"
    assert not previous.exists()
    installer.run("install", tmp_path, second, live=False)
    assert (revision(target), revision(previous)) == ("2", "1")
    installer.run("rollback", tmp_path, None, live=False)
    assert (revision(target), revision(previous)) == ("1", "2")
    assert (revision(first), revision(second)) == ("1", "2")
    assert {file.name: file.read_bytes() for file in profile.iterdir()} == records


def test_runtime_failure_keeps_installed_and_previous_bundles(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    target = bundle(tmp_path / installer.BUNDLE_NAME, "current")
    previous = bundle(tmp_path / ".translator-dev-install/previous.app", "previous")
    previous.parent.chmod(0o700)
    candidate = bundle(tmp_path / "candidate.app", "candidate")

    def fail_runtime(_app: Path, _work: Path) -> None:
        raise installer.InstallError("isolated launcher failed")

    monkeypatch.setattr(installer, "require_runtime", fail_runtime)
    with pytest.raises(installer.InstallError, match="isolated launcher failed"):
        installer.run("install", tmp_path, candidate, live=False)
    assert (revision(target), revision(previous)) == ("current", "previous")


def test_ping_failure_restores_both_slots_and_relaunches_old_app(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    target = bundle(tmp_path / installer.BUNDLE_NAME, "current")
    previous = bundle(tmp_path / ".translator-dev-install/previous.app", "previous")
    previous.parent.chmod(0o700)
    candidate = bundle(tmp_path / "candidate.app", "candidate")
    operations: list[tuple[str, str]] = []

    def workspace(action: str, app: Path) -> str:
        assert app == target
        operations.append((action, revision(app)))
        return "quit" if action == "stop" else "3421"

    async def fail_ping(_socket: Path, app_pid: int) -> int:
        assert app_pid == 3421
        raise installer.InstallError("ping failed")

    monkeypatch.setattr(installer, "workspace", workspace)
    monkeypatch.setattr(installer, "ensure_socket_idle", lambda _socket: None)
    monkeypatch.setattr(installer, "wait_for_backend", fail_ping)
    with pytest.raises(installer.InstallError, match="ping failed"):
        installer.run("install", tmp_path, candidate, live=True)
    assert (revision(target), revision(previous)) == ("current", "previous")
    assert operations == [
        ("stop", "current"),
        ("start", "candidate"),
        ("stop", "candidate"),
        ("start", "current"),
    ]


def test_staging_rejects_a_symlink_to_applications(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    link = tmp_path / "stage"
    link.symlink_to(installer.APPLICATIONS, target_is_directory=True)
    monkeypatch.setattr(
        sys, "argv", ["macos_dev_install", "install", "--stage-dir", str(link)]
    )
    monkeypatch.setattr(
        installer,
        "run",
        lambda *_args, **_kwargs: pytest.fail("unsafe staging destination"),
    )
    assert installer.main() == 1
    assert "staging requires a private directory under /tmp" in capsys.readouterr().err


def test_live_socket_is_refused_and_stale_socket_is_left_alone() -> None:
    with tempfile.TemporaryDirectory(dir="/tmp") as temporary:
        endpoint = Path(temporary) / "backend.sock"
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(endpoint))
            listener.listen()
            with pytest.raises(installer.InstallError, match="already occupied"):
                installer.ensure_socket_idle(endpoint)
        installer.ensure_socket_idle(endpoint)
        assert endpoint.is_socket()
