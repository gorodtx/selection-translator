"""Build, install and roll back the local macOS development app."""

from __future__ import annotations

import argparse
import asyncio
from collections.abc import Iterator
from contextlib import contextmanager
import ctypes
import errno
import fcntl
from pathlib import Path
import os
import plistlib
import pwd
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
from types import FrameType

from scripts.check_macos_bundle_runtime import check, object_map, request

ROOT = Path(__file__).resolve().parents[1]
BUNDLE_NAME = "Translator.app"
BUNDLE_ID = "com.translator.desktop"
ACCESSIBILITY_REQUESTED = "accessibilityPermissionRequested"
APPLICATIONS = Path("/Applications")
CODESIGN = "/usr/bin/codesign"
RENAME_SWAP = 0x00000002  # Darwin renamex_np: atomically exchange directory entries.
RENAME_EXCL = 0x00000004  # Refuse to overwrite a destination that appeared meanwhile.


class InstallError(Exception):
    pass


def log(message: str) -> None:
    print(f"[macos-dev] {message}", flush=True)


def directory_identity(path: Path) -> tuple[int, int] | None:
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISDIR(info.st_mode):
        raise InstallError(f"expected an ordinary directory: {path}")
    return info.st_dev, info.st_ino


@contextmanager
def locked_state(state: Path) -> Iterator[None]:
    state.mkdir(mode=0o700, exist_ok=True)
    if directory_identity(state) is None:
        raise InstallError(f"state directory disappeared: {state}")
    info = state.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise InstallError(
            f"expected a private state directory owned by this user: {state}"
        )
    descriptor = os.open(state / "lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            raise InstallError(f"expected a regular lock file in {state}")
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise InstallError(
                f"another install or rollback is active in {state}"
            ) from error
        yield
    finally:
        os.close(descriptor)


def switch_bundles(source: Path, destination: Path, replace: bool) -> None:
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(
        os.fsencode(source),
        os.fsencode(destination),
        RENAME_SWAP if replace else RENAME_EXCL,
    ):
        code = ctypes.get_errno()
        raise InstallError(
            f"cannot move {source} to {destination}: {os.strerror(code)}"
        )


def verify_bundle(app: Path) -> None:
    if directory_identity(app) is None:
        raise InstallError(f"app bundle missing: {app}")
    with (app / "Contents/Info.plist").open("rb") as plist:
        info = object_map(plistlib.load(plist))
    if (
        info.get("CFBundleIdentifier") != BUNDLE_ID
        or info.get("CFBundleExecutable") != "Translator"
    ):
        raise InstallError(f"unexpected bundle identity: {app}")
    subprocess.run([CODESIGN, "--verify", "--deep", "--strict", str(app)], check=True)


def copy_bundle(source: Path, destination: Path) -> None:
    verify_bundle(source)
    subprocess.run(["/usr/bin/ditto", str(source), str(destination)], check=True)
    verify_bundle(destination)


def require_runtime(app: Path, work: Path) -> None:
    if asyncio.run(check(app, work / "bundle-runtime.json")) != 0:
        raise InstallError("embedded runtime check failed")


def signing_identity_changed(old: Path, new: Path) -> bool:
    requirement = subprocess.check_output(
        [CODESIGN, "-d", "-r-", str(old)], stderr=subprocess.PIPE, text=True
    )
    prefix = "designated => "
    designated = next(
        (
            line.removeprefix(prefix)
            for raw in requirement.splitlines()
            if (line := raw.removeprefix("# ")).startswith(prefix)
        ),
        "",
    )
    if not designated:
        raise InstallError(f"could not determine the designated requirement for {old}")
    command = [CODESIGN, "--verify", "-R", f"={designated}", str(new)]
    result = subprocess.run(command, capture_output=True, check=False)
    if result.returncode not in {0, 3}:
        raise InstallError(f"could not compare the signing identity of {new}")
    return result.returncode == 3


def workspace(action: str, app: Path) -> str:
    return subprocess.check_output(
        [
            "/usr/bin/swift",
            str(ROOT / "scripts/macos_dev_install_workspace.swift"),
            action,
            str(app),
        ],
        timeout=25,
        text=True,
    ).strip()


def ensure_socket_idle(path: Path) -> None:
    if len(os.fsencode(path)) > 103:
        raise InstallError(f"Unix socket path exceeds 103 bytes: {path}")
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(1)
        try:
            connection.connect(str(path))
        except OSError as error:
            if error.errno in {errno.ENOENT, errno.ECONNREFUSED}:
                return
            raise
    raise InstallError(f"backend socket is already occupied: {path}")


async def wait_for_backend(path: Path, app_pid: int) -> int:
    async with asyncio.timeout(40):
        while True:
            os.kill(app_pid, 0)  # Existence check, without delivering a signal.
            try:
                reader, writer = await asyncio.open_unix_connection(str(path))
            except (FileNotFoundError, ConnectionRefusedError):
                await asyncio.sleep(0.25)
                continue
            try:
                ping = await request(reader, writer, 1, "ping")
            finally:
                writer.close()
                await writer.wait_closed()
            pid = ping.get("pid")
            version = ping.get("protocol")
            if (
                type(pid) is not int
                or pid <= 0
                or type(version) is not int
                or version != 1
                or object_map(ping.get("capabilities")).get("history_persistence")
                is not True
            ):
                raise InstallError(
                    "backend ping reported an incompatible protocol or missing History capability"
                )
            parent_pid = subprocess.check_output(
                ["/bin/ps", "-p", str(pid), "-o", "ppid="], text=True, timeout=3
            ).strip()
            if parent_pid != str(app_pid):
                raise InstallError(
                    "backend ping did not come from the launched app's child process"
                )
            return pid


def backend_socket_path() -> Path:
    return (
        Path(pwd.getpwuid(os.getuid()).pw_dir)
        / "Library/Application Support/Translator/run-app/backend.sock"
    )


def start_verified_app(target: Path, socket_path: Path) -> int:
    pid = int(workspace("start", target))
    if pid <= 0:
        raise InstallError("Launch Services did not return a positive PID")
    try:
        backend_pid = asyncio.run(wait_for_backend(socket_path, pid))
    except TimeoutError as error:
        raise InstallError(f"backend ping timed out on {socket_path}") from error
    log(f"Backend ping passed (app PID {pid}, child PID {backend_pid}).")
    return pid


def has_prior_accessibility_request() -> bool:
    # Check only this key, before the new app can set it on its first launch.
    result = subprocess.run(
        ["/usr/bin/defaults", "read", BUNDLE_ID, ACCESSIBILITY_REQUESTED],
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )
    if result.returncode == 0:
        return True
    if result.returncode == 1 and "does not exist" in result.stderr:
        return False
    raise InstallError("could not check Translator's previous Accessibility request")


def reset_accessibility_permission() -> None:
    subprocess.run(
        ["/usr/bin/tccutil", "reset", "Accessibility", BUNDLE_ID],
        check=True,
        timeout=10,
    )
    try:
        subprocess.run(
            [
                "/usr/bin/defaults",
                "write",
                BUNDLE_ID,
                ACCESSIBILITY_REQUESTED,
                "-bool",
                "false",
            ],
            check=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise InstallError(
            f"Accessibility permission was reset, but the prompt flag could not be updated: {error}"
        ) from error


def refresh_accessibility_after_activation(target: Path) -> int:
    # The bundle has already passed its first launch and ping. macOS cannot restore
    # a reset grant, so no failure from this point can roll back the bundle swap.
    socket_path = backend_socket_path()
    try:
        workspace("stop", target)
        ensure_socket_idle(socket_path)
    except (OSError, ValueError, InstallError, subprocess.SubprocessError) as error:
        raise InstallError(
            f"Verified bundle retained; Accessibility refresh could not start: {error}"
        ) from error

    try:
        log(
            f"Active bundle verified. Resetting Accessibility for {BUNDLE_ID} before restarting it."
        )
        reset_accessibility_permission()
    except (OSError, InstallError, subprocess.SubprocessError) as error:
        try:
            start_verified_app(target, socket_path)
        except (
            OSError,
            ValueError,
            AssertionError,
            InstallError,
            subprocess.SubprocessError,
        ) as restart_error:
            log(f"Could not restart the verified app: {restart_error}")
        raise InstallError(
            f"Verified bundle retained; Accessibility refresh failed: {error}. "
            "Check Translator under System Settings > Privacy & Security > Accessibility."
        ) from error

    try:
        return start_verified_app(target, socket_path)
    except (
        OSError,
        ValueError,
        AssertionError,
        InstallError,
        subprocess.SubprocessError,
    ) as error:
        raise InstallError(
            f"Verified bundle retained after the Accessibility reset; restart or ping failed: {error}"
        ) from error


def read_accessibility_trust(pid: int) -> bool | None:
    # Translator already records its own AXIsProcessTrusted result at startup.
    try:
        result = subprocess.run(
            [
                "/usr/bin/log",
                "show",
                "--last",
                "2m",
                "--style",
                "compact",
                "--predicate",
                f'processIdentifier == {pid} AND eventMessage BEGINSWITH "[translator] accessibility granted="',
            ],
            capture_output=True,
            check=True,
            text=True,
            timeout=8,
        )
        states = re.findall(
            r"\[translator\] accessibility granted=(true|false)\b", result.stdout
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return states[-1] == "true" if states else None


def report_accessibility(trusted: bool | None) -> None:
    if trusted is False:
        log(
            "Accessibility is not granted. Enable Translator manually in System Settings > Privacy & Security > Accessibility."
        )
    elif trusted is True:
        log("Accessibility granted (reported by the launched app).")
    else:
        log(
            "Accessibility could not be observed. Check Translator in System Settings > Privacy & Security > Accessibility."
        )


def activate(
    incoming: Path,
    target: Path,
    target_identity: tuple[int, int] | None,
    *,
    live: bool,
    backup: tuple[Path, Path] | None = None,
) -> int | None:
    """Activate the prepared bundle. A pair in backup publishes the old bundle first."""
    incoming_identity = directory_identity(incoming)
    if incoming_identity is None:
        raise InstallError(f"prepared bundle missing: {incoming}")
    was_running = False
    backup_copy_identity = directory_identity(backup[0]) if backup is not None else None
    backup_identity = directory_identity(backup[1]) if backup is not None else None
    current_exists = target_identity is not None
    socket_path = backend_socket_path()
    try:
        if directory_identity(target) != target_identity:
            raise InstallError(f"target changed during preparation: {target}")
        if live:
            was_running = workspace("stop", target) == "quit"
            ensure_socket_idle(socket_path)
        if directory_identity(target) != target_identity:
            raise InstallError(f"target changed before the swap: {target}")
        if backup is not None:
            copy, previous = backup
            if (
                backup_copy_identity is None
                or directory_identity(previous) != backup_identity
            ):
                raise InstallError(f"backup changed during preparation: {previous}")
            switch_bundles(copy, previous, backup_identity is not None)
            log(f"Previous bundle saved at {previous}")
        switch_bundles(incoming, target, current_exists)
        verify_bundle(target)
        if not live:
            return None
        return start_verified_app(target, socket_path)
    except BaseException:
        try:
            if directory_identity(target) == incoming_identity:
                if live:
                    workspace("stop", target)
                switch_bundles(target, incoming, current_exists)
                log("Restored the original app slot after the failure.")
            if backup is not None and backup_copy_identity is not None:
                copy, previous = backup
                if directory_identity(previous) == backup_copy_identity:
                    switch_bundles(previous, copy, backup_identity is not None)
        except Exception as error:
            raise InstallError(
                f"automatic restoration stopped: {error}; inspect {incoming} and the previous bundle before retrying"
            ) from error
        if was_running:
            try:
                workspace("start", target)
                log("Relaunched the original app; check its backend in Settings.")
            except (OSError, subprocess.SubprocessError) as error:
                log(f"Could not relaunch the original app: {error}")
        raise


def run(
    action: str, destination: Path, supplied_app: Path | None, *, live: bool
) -> None:
    target = destination / BUNDLE_NAME
    state = destination / ".translator-dev-install"
    previous = state / "previous.app"
    with locked_state(state):
        starting_identity = directory_identity(target)
        if starting_identity is not None:
            verify_bundle(target)
        work = Path(tempfile.mkdtemp(prefix=f"{action}-", dir=state))
        try:
            if action == "install":
                source = supplied_app
                if source is None:
                    # Build outside Applications, retaining the existing builder guards.
                    with tempfile.TemporaryDirectory(
                        prefix="tr-dev-build-", dir="/tmp"
                    ) as build:
                        subprocess.run(
                            [str(ROOT / "scripts/build_macos_app.sh"), "--out", build],
                            check=True,
                        )
                        incoming = work / BUNDLE_NAME
                        copy_bundle(Path(build) / BUNDLE_NAME, incoming)
                else:
                    incoming = work / BUNDLE_NAME
                    copy_bundle(source, incoming)
                require_runtime(incoming, work)
                backup = None
                if starting_identity is not None:
                    backup_copy = work / "backup.app"
                    copy_bundle(target, backup_copy)
                    backup = backup_copy, previous
            else:
                incoming = previous
                verify_bundle(incoming)
                if not live:
                    require_runtime(incoming, work)
                backup = None

            identity_changed = (
                live
                and starting_identity is not None
                and signing_identity_changed(target, incoming)
            )
            reinstall = (
                live
                and starting_identity is None
                and (
                    directory_identity(previous) is not None
                    or has_prior_accessibility_request()
                )
            )
            log(f"Activating {target}; transaction files are in {work}")
            pid = activate(
                incoming,
                target,
                starting_identity,
                live=live,
                backup=backup,
            )
        except BaseException:
            # Keep the exact bundles and diagnostics if a failed recovery needs manual inspection.
            log(f"Transaction files retained at {work}")
            raise
        try:
            shutil.rmtree(work)
        except OSError:
            log(f"The verified app is in place; cleanup files remain at {work}")
        if pid is not None:
            if identity_changed:
                pid = refresh_accessibility_after_activation(target)
            trusted = read_accessibility_trust(pid)
            if reinstall and trusted is False:
                pid = refresh_accessibility_after_activation(target)
                trusted = read_accessibility_trust(pid)
            report_accessibility(trusted)
        else:
            log("Staging complete. Embedded runtime checked; the GUI was not launched.")
        log(f"{action} complete: {target}")


def terminate(_signal_number: int, _frame: FrameType | None) -> None:
    raise KeyboardInterrupt


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("install", "rollback"))
    parser.add_argument(
        "--stage-dir",
        type=Path,
        help="existing private directory under /tmp; no GUI launch",
    )
    parser.add_argument(
        "--app", type=Path, help="use a prebuilt complete app for staging an install"
    )
    args = parser.parse_args()
    if args.app is not None and (args.stage_dir is None or args.action != "install"):
        parser.error("--app is only supported for install with --stage-dir")
    if sys.platform != "darwin" or os.getuid() == 0:
        parser.error("run on macOS as the current desktop user, without sudo")
    signal.signal(signal.SIGTERM, terminate)
    try:
        destination = APPLICATIONS
        if args.stage_dir is not None:
            destination = args.stage_dir.resolve(strict=True)
            if not destination.is_relative_to(
                Path("/private/tmp")
            ) or destination == Path("/private/tmp"):
                raise InstallError("staging requires a private directory under /tmp")
            info = destination.stat()
            if (
                not stat.S_ISDIR(info.st_mode)
                or info.st_uid != os.getuid()
                or info.st_mode & 0o077
            ):
                raise InstallError(
                    f"staging directory must be private and owned by this user: {destination}"
                )
        run(args.action, destination, args.app, live=args.stage_dir is None)
    except (
        AssertionError,
        KeyboardInterrupt,
        OSError,
        ValueError,
        InstallError,
        subprocess.SubprocessError,
    ) as error:
        print(f"[macos-dev] {type(error).__name__}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
