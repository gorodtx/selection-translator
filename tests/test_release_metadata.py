from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys

import pytest

SCRIPT = Path("dev/scripts/release_metadata.py")


def test_build_db_bundle_cli_emits_lock_and_assets(tmp_path: Path) -> None:
    repo_root = tmp_path / "repo"
    bases_dir = (
        repo_root
        / "translate_logic"
        / "infrastructure"
        / "language_base"
        / "offline_language_base"
    )
    bases_dir.mkdir(parents=True)
    (bases_dir / "primary.sqlite3").write_bytes(b"primary-db")
    (bases_dir / "fallback.sqlite3").write_bytes(b"fallback-db")
    (bases_dir / "definitions_pack.sqlite3").write_bytes(b"definitions-db")

    assets_dir = tmp_path / "dist" / "db_bundle"
    out_file = tmp_path / "db-bundle.lock.json"
    lock_file = tmp_path / "scripts" / "db-bundle.lock.json"
    lock_file.parent.mkdir(parents=True)

    completed = subprocess.run(
        [
            sys.executable,
            str(SCRIPT),
            "build-db-bundle",
            "--root",
            str(repo_root),
            "--repo",
            "example/repo",
            "--assets-dir",
            str(assets_dir),
            "--out-file",
            str(out_file),
            "--write-lock",
            str(lock_file),
        ],
        check=True,
        capture_output=True,
        text=True,
    )

    payload = json.loads(out_file.read_text(encoding="utf-8"))
    assert payload["repo"] == "example/repo"
    assert payload["tag"] == completed.stdout.strip()
    assert payload["manifest_asset"] == "db-assets.sha256"
    assert (assets_dir / "db-assets.sha256").is_file()
    assert json.loads(lock_file.read_text(encoding="utf-8")) == payload
    assert {name: entry["size"] for name, entry in payload["assets"].items()} == {
        "primary.sqlite3": len(b"primary-db"),
        "fallback.sqlite3": len(b"fallback-db"),
        "definitions_pack.sqlite3": len(b"definitions-db"),
    }


def test_build_release_manifest_cli_includes_db_bundle_reference(
    tmp_path: Path,
) -> None:
    assets_dir = tmp_path / "dist" / "release"
    assets_dir.mkdir(parents=True)
    (assets_dir / "translator-app.tar.gz").write_bytes(b"app-archive")
    (assets_dir / "translator-extension.zip").write_bytes(b"extension-archive")

    install_script = assets_dir / "install.sh"
    install_script.write_text("#!/usr/bin/env bash\n", encoding="utf-8")

    db_lock = tmp_path / "db-bundle.lock.json"
    db_lock.write_text(
        json.dumps(
            {
                "format_version": 1,
                "repo": "example/repo",
                "tag": "db-123456789abc",
                "manifest_asset": "db-assets.sha256",
                "schema_version": 1,
                "assets": {
                    "primary.sqlite3": {
                        "name": "primary.sqlite3",
                        "sha256": "a" * 64,
                    },
                    "fallback.sqlite3": {
                        "name": "fallback.sqlite3",
                        "sha256": "b" * 64,
                    },
                    "definitions_pack.sqlite3": {
                        "name": "definitions_pack.sqlite3",
                        "sha256": "c" * 64,
                    },
                },
            },
            indent=2,
            sort_keys=True,
        )
        + "\n",
        encoding="utf-8",
    )

    out_file = tmp_path / "release-manifest.json"
    subprocess.run(
        [
            sys.executable,
            str(SCRIPT),
            "build-release-manifest",
            "--repo",
            "example/repo",
            "--release-tag",
            "v9.9.9",
            "--assets-dir",
            str(assets_dir),
            "--install-script",
            str(install_script),
            "--db-lock",
            str(db_lock),
            "--out-file",
            str(out_file),
        ],
        check=True,
    )

    payload = json.loads(out_file.read_text(encoding="utf-8"))
    assert payload["release"] == {"repo": "example/repo", "tag": "v9.9.9"}
    assert payload["code_manifest_asset"] == "release-assets.sha256"
    assert set(payload["code_assets"]) == {
        "install.sh",
        "translator-app.tar.gz",
        "translator-extension.zip",
    }
    assert payload["db_bundle"]["tag"] == "db-123456789abc"


@pytest.mark.parametrize("tag", ["v9.9.9", "linux-v9.9.9", "linux-v9.9.9-rc.1"])
def test_release_manifest_stays_linux_only_without_macos_assets(
    tmp_path: Path, tag: str
) -> None:
    from dev.scripts.release_metadata import build_release_manifest

    assets = tmp_path / "assets"
    assets.mkdir()
    for name in ("translator-app.tar.gz", "translator-extension.zip"):
        (assets / name).write_bytes(b"code")
    install = tmp_path / "install.sh"
    install.write_text("#!/usr/bin/env bash\n", encoding="utf-8")

    manifest = build_release_manifest(
        repo="gorodtx/selection_translator_anki",
        release_tag=tag,
        assets_dir=assets,
        install_script=install,
        db_bundle={"tag": "db-test"},
    )

    assert manifest["release"]["tag"] == tag
    assert manifest["platforms"] == ["linux-gnome"]
    assert set(manifest["code_assets"]) == {
        "translator-app.tar.gz",
        "translator-extension.zip",
        "install.sh",
    }


def test_release_manifest_records_macos_assets_when_they_are_built(
    tmp_path: Path,
) -> None:
    from dev.scripts.release_metadata import build_release_manifest, sha256_file

    assets = tmp_path / "assets"
    assets.mkdir()
    for name in ("translator-app.tar.gz", "translator-extension.zip"):
        (assets / name).write_bytes(b"code")
    dmg_name = "Translator-9.9.9-macos-arm64.dmg"
    (assets / dmg_name).write_bytes(b"macos-bundle")
    install = tmp_path / "install.sh"
    install.write_text("#!/usr/bin/env bash\n", encoding="utf-8")

    manifest = build_release_manifest(
        repo="gorodtx/selection_translator_anki",
        release_tag="v9.9.9",
        assets_dir=assets,
        install_script=install,
        db_bundle={"tag": "db-test"},
    )

    assert manifest["platforms"] == ["linux-gnome", "macos"]
    entry = manifest["code_assets"][dmg_name]
    assert entry["sha256"] == sha256_file(assets / dmg_name)
    assert set(manifest["code_assets"]) == {
        "translator-app.tar.gz",
        "translator-extension.zip",
        "install.sh",
        dmg_name,
    }
    # The offline bases still travel in their own bundle, never in a code asset.
    assert manifest["db_bundle"]["tag"] == "db-test"


def test_legacy_macos_files_cannot_advertise_an_installation(
    tmp_path: Path,
) -> None:
    from dev.scripts.release_metadata import build_release_manifest

    assets = tmp_path / "assets"
    assets.mkdir()
    for name in (
        "translator-app.tar.gz",
        "translator-extension.zip",
        "Translator-macos.zip",
    ):
        (assets / name).write_bytes(b"code")
    legacy = assets / "install_macos.sh"
    legacy.write_text("#!/bin/sh\n", encoding="utf-8")
    install = tmp_path / "install.sh"
    install.write_text("#!/bin/sh\n", encoding="utf-8")
    manifest = build_release_manifest(
        repo="gorodtx/selection_translator_anki",
        release_tag="v9.9.9",
        assets_dir=assets,
        install_script=install,
        db_bundle={"tag": "db-test"},
    )

    assert manifest["platforms"] == ["linux-gnome"]
    assert set(manifest["code_assets"]) == {
        "translator-app.tar.gz",
        "translator-extension.zip",
        "install.sh",
    }


@pytest.mark.parametrize(
    "tag", ["9.9.9", "v9.9.9", "v9.9.9-rc.1", "macos-v9.9.9", "macos-v9.9.9-rc.1"]
)
def test_macos_dmg_name_uses_only_the_app_version(tag: str) -> None:
    from dev.scripts.release_metadata import macos_code_asset_files

    assert macos_code_asset_files(tag) == ("Translator-9.9.9-macos-arm64.dmg",)


@pytest.mark.parametrize("tag", ["macos-v9.9.9", "macos-v9.9.9-rc.1"])
def test_macos_release_manifest_uses_its_own_tag_and_assets(
    tmp_path: Path, tag: str
) -> None:
    from dev.scripts.release_metadata import sha256_file

    assets = tmp_path / "assets"
    assets.mkdir()
    dmg = assets / "Translator-9.9.9-macos-arm64.dmg"
    dmg.write_bytes(b"macOS release")
    checksum_name = f"{dmg.name}.sha256"
    (assets / checksum_name).write_text(f"{sha256_file(dmg)}  {dmg.name}\n")
    (assets / "translator-app.tar.gz").write_bytes(b"unrelated Linux asset")
    db_lock = tmp_path / "db-lock.json"
    db_lock.write_text('{"tag": "db-test"}')
    out_file = tmp_path / "release-manifest.json"

    subprocess.run(
        [
            sys.executable,
            str(SCRIPT),
            "build-release-manifest",
            "--repo",
            "example/repo",
            "--release-tag",
            tag,
            "--assets-dir",
            str(assets),
            "--db-lock",
            str(db_lock),
            "--out-file",
            str(out_file),
        ],
        check=True,
    )
    payload = json.loads(out_file.read_text(encoding="utf-8"))
    assert payload["release"] == {"repo": "example/repo", "tag": tag}
    assert payload["platforms"] == ["macos"]
    assert payload["db_bundle"] == {"tag": "db-test"}
    assert payload["code_manifest_asset"] == checksum_name
    assert payload["code_assets"] == {
        dmg.name: {
            "name": dmg.name,
            "sha256": sha256_file(dmg),
            "download_url": f"https://github.com/example/repo/releases/download/{tag}/{dmg.name}",
        }
    }


def test_macos_release_manifest_requires_the_matching_dmg(tmp_path: Path) -> None:
    from dev.scripts.release_metadata import build_release_manifest

    (tmp_path / "Translator-9.9.8-macos-arm64.dmg").write_bytes(b"older image")
    with pytest.raises(FileNotFoundError, match=r"Translator-9\.9\.9-macos-arm64\.dmg"):
        build_release_manifest(
            repo="example/repo",
            release_tag="macos-v9.9.9",
            assets_dir=tmp_path,
            db_bundle={"tag": "db-test"},
        )


def test_macos_release_manifest_refuses_a_stale_checksum(tmp_path: Path) -> None:
    from dev.scripts.release_metadata import build_release_manifest

    name = "Translator-9.9.9-macos-arm64.dmg"
    (tmp_path / name).write_bytes(b"signed image")
    (tmp_path / f"{name}.sha256").write_text(f"{'0' * 64}  {name}\n")
    with pytest.raises(ValueError, match="macOS DMG checksum differs"):
        build_release_manifest(
            repo="example/repo",
            release_tag="macos-v9.9.9",
            assets_dir=tmp_path,
            db_bundle={"tag": "db-test"},
        )
