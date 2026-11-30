from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
from types import SimpleNamespace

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

    def unexpected_command(argv: list[str], **_kwargs: object) -> None:
        pytest.fail(f"unexpected host command: {argv}")

    monkeypatch.setattr(
        installer,
        "subprocess",
        SimpleNamespace(
            run=unexpected_command, SubprocessError=subprocess.SubprocessError
        ),
    )


@dataclass
class Desktop:
    target: Path
    operations: list[tuple[str, str]] = field(default_factory=list)
    grant: str | None = "current"
    requested: bool | None = True
    running: bool = True
    launches: int = 0
    fail_at: str = ""
    trust_observable: bool = True

    def workspace(self, action: str, app: Path) -> str:
        assert app == self.target
        build = revision(app) if app.exists() else "missing"
        self.operations.append((action, build))
        if action == "stop":
            was_running, self.running = self.running, False
            return "quit" if was_running else "stopped"
        self.launches += 1
        if self.fail_at == f"launch {self.launches}":
            raise installer.InstallError(self.fail_at)
        self.running = True
        if not self.requested:
            self.requested = True
            if self.grant != build:
                self.operations.append(("prompt", build))
        return str(self.launches)

    async def ping(self, _socket: Path, pid: int) -> int:
        assert pid == self.launches
        self.operations.append(("ping", revision(self.target)))
        if self.fail_at == f"ping {self.launches}":
            raise installer.InstallError(self.fail_at)
        return pid + 10

    def trust(self, pid: int) -> bool | None:
        assert pid == self.launches
        return self.grant == revision(self.target) if self.trust_observable else None

    def command(
        self, argv: list[str], **_kwargs: object
    ) -> subprocess.CompletedProcess[str]:
        _, action, *args = argv
        assert argv[0] == (
            "/usr/bin/tccutil" if action == "reset" else "/usr/bin/defaults"
        )
        self.operations.append(
            (action, revision(self.target) if self.target.exists() else "missing")
        )
        if self.fail_at == action:
            if action == "read":
                return subprocess.CompletedProcess(argv, 1, "", "permission denied")
            raise subprocess.CalledProcessError(1, argv)
        if action == "reset":
            assert args == ["Accessibility", "com.translator.desktop"]
            assert not self.running
            self.grant = None
        elif action == "write":
            assert args == [
                "com.translator.desktop",
                "accessibilityPermissionRequested",
                "-bool",
                "false",
            ]
            assert not self.running
            self.requested = False
        elif action == "read":
            assert args == [
                "com.translator.desktop",
                "accessibilityPermissionRequested",
            ]
            if self.requested is None:
                return subprocess.CompletedProcess(
                    argv, 1, "", "The domain/default pair does not exist"
                )
            return subprocess.CompletedProcess(argv, 0, str(int(self.requested)), "")
        else:
            pytest.fail(f"unexpected host command: {argv}")
        return subprocess.CompletedProcess(argv, 0, "", "")


@pytest.fixture
def desktop(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Desktop:
    fake = Desktop(tmp_path / installer.BUNDLE_NAME)
    monkeypatch.setattr(installer, "workspace", fake.workspace)
    monkeypatch.setattr(installer, "ensure_socket_idle", lambda _socket: None)
    monkeypatch.setattr(installer, "wait_for_backend", fake.ping)
    monkeypatch.setattr(installer, "read_accessibility_trust", fake.trust)
    monkeypatch.setattr("scripts.macos_dev_install.subprocess.run", fake.command)
    return fake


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


@pytest.mark.parametrize("failure", ["launch 1", "ping 1"])
def test_failed_activation_restores_both_slots_and_preserves_grant(
    tmp_path: Path, desktop: Desktop, failure: str
) -> None:
    target = bundle(desktop.target, "current")
    previous = bundle(tmp_path / ".translator-dev-install/previous.app", "previous")
    previous.parent.chmod(0o700)
    candidate = bundle(tmp_path / "candidate.app", "candidate")
    desktop.fail_at = failure

    with pytest.raises(installer.InstallError, match=failure):
        installer.run("install", tmp_path, candidate, live=True)
    assert (revision(target), revision(previous)) == ("current", "previous")
    assert desktop.grant == "current"
    assert desktop.requested is True
    expected = [
        ("stop", "current"),
        ("start", "candidate"),
    ]
    if failure == "ping 1":
        expected.append(("ping", "candidate"))
    assert desktop.operations == [
        *expected,
        ("stop", "candidate"),
        ("start", "current"),
    ]


@pytest.mark.parametrize("action", ["install", "rollback"])
def test_live_signature_change_resets_accessibility_after_first_ping(
    tmp_path: Path, desktop: Desktop, action: str
) -> None:
    target = bundle(desktop.target, "current")
    previous = tmp_path / ".translator-dev-install/previous.app"
    if action == "rollback":
        previous.parent.mkdir(mode=0o700)
        bundle(previous, "candidate")
        candidate = None
    else:
        candidate = bundle(tmp_path / "candidate.app", "candidate")
    installer.run(action, tmp_path, candidate, live=True)

    assert (revision(target), revision(previous)) == ("candidate", "current")
    assert desktop.operations == [
        ("stop", "current"),
        ("start", "candidate"),
        ("ping", "candidate"),
        ("stop", "candidate"),
        ("reset", "candidate"),
        ("write", "candidate"),
        ("start", "candidate"),
        ("prompt", "candidate"),
        ("ping", "candidate"),
    ]


def test_staging_and_unchanged_signing_skip_host_permission_commands(
    tmp_path: Path, desktop: Desktop
) -> None:
    candidate = bundle(tmp_path / "candidate.app", "candidate")
    installer.run("install", tmp_path, candidate, live=False)
    assert revision(desktop.target) == "candidate"
    installer.run("install", tmp_path, candidate, live=True)
    assert desktop.operations == [
        ("stop", "candidate"),
        ("start", "candidate"),
        ("ping", "candidate"),
    ]


@pytest.mark.parametrize("failure", ["reset", "write", "launch 2", "ping 2"])
def test_refresh_failure_keeps_verified_bundle_and_backup(
    tmp_path: Path, desktop: Desktop, failure: str
) -> None:
    target = bundle(desktop.target, "current")
    previous = tmp_path / ".translator-dev-install/previous.app"
    candidate = bundle(tmp_path / "candidate.app", "candidate")
    desktop.fail_at = failure
    with pytest.raises(installer.InstallError, match="Verified bundle retained"):
        installer.run("install", tmp_path, candidate, live=True)

    assert (revision(target), revision(previous)) == ("candidate", "current")
    actions = [action for action, _build in desktop.operations]
    if failure == "reset":
        assert "write" not in actions
        assert (desktop.grant, desktop.requested) == ("current", True)
    else:
        assert actions.index("ping") < actions.index("reset") < actions.index("write")
        assert desktop.grant is None
        assert desktop.requested is (failure != "launch 2")
    assert actions.count("start") == 2


@pytest.mark.parametrize(
    ("requested", "has_backup", "should_reset"),
    [(None, False, False), (True, False, True), (True, True, True)],
)
def test_missing_target_distinguishes_first_install_and_reinstall(
    tmp_path: Path,
    desktop: Desktop,
    requested: bool | None,
    has_backup: bool,
    should_reset: bool,
) -> None:
    candidate = bundle(tmp_path / "candidate.app", "candidate")
    desktop.requested = requested
    desktop.running = False
    if has_backup:
        previous = tmp_path / ".translator-dev-install/previous.app"
        previous.parent.mkdir(mode=0o700)
        bundle(previous, "old backup")
    installer.run("install", tmp_path, candidate, live=True)

    assert revision(desktop.target) == "candidate"
    assert (("read", "missing") in desktop.operations) is not has_backup
    assert (("reset", "candidate") in desktop.operations) is should_reset
    assert (("write", "candidate") in desktop.operations) is should_reset
    assert desktop.operations.count(("prompt", "candidate")) == 1


@pytest.mark.parametrize("trust_observable", [True, False])
def test_reinstall_keeps_grant_without_evidence_of_staleness(
    tmp_path: Path, desktop: Desktop, trust_observable: bool
) -> None:
    candidate = bundle(tmp_path / "candidate.app", "candidate")
    desktop.running = False
    desktop.grant = "candidate"
    desktop.trust_observable = trust_observable
    installer.run("install", tmp_path, candidate, live=True)

    assert desktop.grant == "candidate"
    assert desktop.operations == [
        ("read", "missing"),
        ("stop", "missing"),
        ("start", "candidate"),
        ("ping", "candidate"),
    ]


def test_prior_request_probe_failure_stops_before_activation(
    tmp_path: Path, desktop: Desktop
) -> None:
    candidate = bundle(tmp_path / "candidate.app", "candidate")
    desktop.fail_at = "read"
    with pytest.raises(installer.InstallError, match="previous Accessibility request"):
        installer.run("install", tmp_path, candidate, live=True)
    assert not desktop.target.exists()
    assert desktop.operations == [("read", "missing")]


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
