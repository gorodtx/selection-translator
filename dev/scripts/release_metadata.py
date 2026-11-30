#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
from collections.abc import Mapping
from pathlib import Path
from typing import Any

OFFLINE_BASE_FILES = (
    "primary.sqlite3",
    "fallback.sqlite3",
    "definitions_pack.sqlite3",
)

CODE_ASSET_FILES = (
    "translator-app.tar.gz",
    "translator-extension.zip",
)

MACOS_TAG_PREFIX = "macos-v"
SEMVER_NUMBER = r"(?:0|[1-9][0-9]*)"
MACOS_RELEASE_TAG = re.compile(
    rf"{MACOS_TAG_PREFIX}({SEMVER_NUMBER}\.{SEMVER_NUMBER}\.{SEMVER_NUMBER})(?:-rc\.{SEMVER_NUMBER})?"
)


def macos_release_version(release_tag: str) -> str:
    match = MACOS_RELEASE_TAG.fullmatch(release_tag)
    if match is None:
        raise ValueError("macOS release tag must be macos-vX.Y.Z or macos-vX.Y.Z-rc.N")
    return match[1]


def macos_code_asset_files(release_tag: str) -> tuple[str]:
    """Name the Finder artifact for new tags and existing legacy releases."""
    if release_tag.startswith(MACOS_TAG_PREFIX):
        return (f"Translator-{macos_release_version(release_tag)}-macos-arm64.dmg",)
    match = re.fullmatch(r"v?([0-9]+\.[0-9]+\.[0-9]+)(?:-rc\.[0-9]+)?", release_tag)
    if match is None:
        raise ValueError("Invalid release tag for the macOS DMG")
    return (f"Translator-{match[1]}-macos-arm64.dmg",)


def _project_root() -> Path:
    return Path(__file__).resolve().parents[2]


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def resolve_local_base_paths(root: Path) -> dict[str, Path]:
    resolved: dict[str, Path] = {}
    candidates = (
        root
        / "translate_logic"
        / "infrastructure"
        / "language_base"
        / "offline_language_base",
        root / "translate_logic" / "language_base" / "offline_language_base",
        root / "offline_language_base",
    )
    for filename in OFFLINE_BASE_FILES:
        for candidate_dir in candidates:
            candidate = candidate_dir / filename
            if candidate.is_file() and candidate.stat().st_size > 0:
                resolved[filename] = candidate
                break
        else:
            missing = ", ".join(str(path / filename) for path in candidates)
            raise FileNotFoundError(f"offline base not found for {filename}: {missing}")
    return resolved


def build_db_assets_manifest_text(digests: Mapping[str, str]) -> str:
    lines = [f"{digests[name]}  {name}" for name in OFFLINE_BASE_FILES]
    return "\n".join(lines) + "\n"


def build_db_bundle_metadata(
    *,
    repo: str,
    asset_paths: Mapping[str, Path],
    schema_version: int = 1,
) -> dict[str, Any]:
    digests = {name: sha256_file(asset_paths[name]) for name in OFFLINE_BASE_FILES}
    manifest_text = build_db_assets_manifest_text(digests)
    bundle_hash = hashlib.sha256(manifest_text.encode("utf-8")).hexdigest()
    bundle_tag = f"db-{bundle_hash[:12]}"
    return {
        "format_version": 1,
        "repo": repo,
        "tag": bundle_tag,
        "schema_version": schema_version,
        "manifest_asset": "db-assets.sha256",
        "assets": {
            name: {
                "name": name,
                "sha256": digests[name],
                "size": asset_paths[name].stat().st_size,
            }
            for name in OFFLINE_BASE_FILES
        },
    }


def verify_published_db_bundle(
    lock: Mapping[str, Any], release: Mapping[str, Any]
) -> None:
    """Check published asset metadata without downloading or hashing SQLite."""
    if release.get("tag_name") != lock["tag"] or release.get("draft") is not False:
        raise ValueError("DB release must be published at the pinned tag")
    assets = {item["name"]: item for item in release.get("assets", [])}
    hashes: dict[str, str] = {}
    for name in OFFLINE_BASE_FILES:
        expected = lock["assets"][name]
        sha = expected["sha256"]
        if not isinstance(sha, str) or re.fullmatch(r"[a-f0-9]{64}", sha) is None:
            raise ValueError(f"Invalid pinned DB hash: {name}")
        actual = assets.get(name)
        if (
            actual is None
            or actual.get("digest") != f"sha256:{sha}"
            or actual.get("size") != expected.get("size")
            or type(expected.get("size")) is not int
            or expected["size"] <= 0
        ):
            raise ValueError(f"Published DB asset differs from lock: {name}")
        hashes[name] = sha
    manifest = build_db_assets_manifest_text(hashes).encode("utf-8")
    manifest_digest = hashlib.sha256(manifest).hexdigest()
    if lock["tag"] != f"db-{manifest_digest[:12]}":
        raise ValueError("Pinned DB tag differs from its content hashes")
    actual_manifest = assets.get(lock["manifest_asset"])
    if (
        actual_manifest is None
        or actual_manifest.get("digest") != f"sha256:{manifest_digest}"
        or actual_manifest.get("size") != len(manifest)
    ):
        raise ValueError("Published DB checksum manifest differs from lock")


def build_release_manifest(
    *,
    repo: str,
    release_tag: str,
    assets_dir: Path,
    db_bundle: Mapping[str, Any],
    install_script: Path | None = None,
) -> dict[str, Any]:
    legacy_tag = (
        f"v{release_tag.removeprefix('linux-v')}"
        if release_tag.startswith("linux-v")
        else release_tag
    )
    macos_assets = macos_code_asset_files(legacy_tag)
    macos_only = release_tag.startswith(MACOS_TAG_PREFIX)
    if macos_only:
        code_assets = {name: assets_dir / name for name in macos_assets}
        platforms = ["macos"]
        code_manifest_asset = f"{macos_assets[0]}.sha256"
    else:
        code_assets = {name: assets_dir / name for name in CODE_ASSET_FILES}
        if install_script is None or not install_script.is_file():
            raise FileNotFoundError(f"missing install script: {install_script}")
        code_assets["install.sh"] = install_script
        platforms = ["linux-gnome"]
        code_manifest_asset = "release-assets.sha256"
        if all((assets_dir / name).is_file() for name in macos_assets):
            code_assets.update({name: assets_dir / name for name in macos_assets})
            platforms.append("macos")

    missing = [name for name, path in code_assets.items() if not path.is_file()]
    if missing:
        raise FileNotFoundError(f"missing code assets: {', '.join(missing)}")
    code_entries = {
        name: {
            "name": name,
            "sha256": sha256_file(path),
        }
        for name, path in code_assets.items()
    }
    if macos_only:
        for name in macos_assets:
            entry = code_entries[name]
            checksum = (assets_dir / code_manifest_asset).read_text(encoding="utf-8")
            if checksum != f"{entry['sha256']}  {name}\n":
                raise ValueError(
                    f"macOS DMG checksum differs from {code_manifest_asset}"
                )
            entry["download_url"] = (
                f"https://github.com/{repo}/releases/download/{release_tag}/{name}"
            )

    return {
        "format_version": 1,
        "release": {
            "repo": repo,
            "tag": release_tag,
        },
        "code_manifest_asset": code_manifest_asset,
        "code_assets": code_entries,
        "platforms": platforms,
        "db_bundle": dict(db_bundle),
    }


def write_sha_manifest(
    path: Path, entries: Mapping[str, str], order: tuple[str, ...]
) -> None:
    lines = [f"{entries[name]}  {name}" for name in order]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def write_json(path: Path, payload: Mapping[str, Any]) -> None:
    path.write_text(
        json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )


def cmd_build_db_bundle(args: argparse.Namespace) -> int:
    root = Path(args.root).resolve()
    assets_dir = Path(args.assets_dir).resolve()
    assets_dir.mkdir(parents=True, exist_ok=True)

    source_paths = resolve_local_base_paths(root)
    copied_paths: dict[str, Path] = {}
    for name, src in source_paths.items():
        dst = assets_dir / name
        shutil.copy2(src, dst)
        copied_paths[name] = dst

    metadata = build_db_bundle_metadata(
        repo=args.repo,
        asset_paths=copied_paths,
        schema_version=args.schema_version,
    )
    write_sha_manifest(
        assets_dir / metadata["manifest_asset"],
        {name: metadata["assets"][name]["sha256"] for name in OFFLINE_BASE_FILES},
        OFFLINE_BASE_FILES,
    )
    write_json(Path(args.out_file).resolve(), metadata)
    if args.write_lock:
        write_json(Path(args.write_lock).resolve(), metadata)
    print(metadata["tag"])
    return 0


def cmd_build_release_manifest(args: argparse.Namespace) -> int:
    db_bundle = json.loads(Path(args.db_lock).read_text(encoding="utf-8"))
    payload = build_release_manifest(
        repo=args.repo,
        release_tag=args.release_tag,
        assets_dir=Path(args.assets_dir).resolve(),
        install_script=Path(args.install_script).resolve()
        if args.install_script
        else None,
        db_bundle=db_bundle,
    )
    write_json(Path(args.out_file).resolve(), payload)
    return 0


def cmd_macos_version(args: argparse.Namespace) -> int:
    try:
        print(macos_release_version(args.tag))
    except ValueError as error:
        print(error, file=sys.stderr)
        return 1
    return 0


def cmd_verify_db_release(args: argparse.Namespace) -> int:
    lock = json.loads(Path(args.db_lock).read_text(encoding="utf-8"))
    if re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", lock["repo"]) is None:
        raise ValueError("Invalid pinned DB repository")
    if re.fullmatch(r"db-[a-f0-9]{12}", lock["tag"]) is None:
        raise ValueError("Invalid pinned DB tag")
    result = subprocess.run(
        ["gh", "api", f"repos/{lock['repo']}/releases/tags/{lock['tag']}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode:
        raise RuntimeError("Cannot verify published DB release; GitHub API failed")
    verify_published_db_bundle(lock, json.loads(result.stdout))
    print(f"{lock['tag']}: existing published DB bundle verified; no SQLite copied")
    return 0


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    db_bundle = sub.add_parser("build-db-bundle")
    db_bundle.add_argument("--root", default=str(_project_root()))
    db_bundle.add_argument("--repo", default="gorodtx/selection_translator_anki")
    db_bundle.add_argument("--assets-dir", required=True)
    db_bundle.add_argument("--out-file", required=True)
    db_bundle.add_argument("--write-lock")
    db_bundle.add_argument("--schema-version", type=int, default=1)
    db_bundle.set_defaults(func=cmd_build_db_bundle)

    release_manifest = sub.add_parser("build-release-manifest")
    release_manifest.add_argument("--repo", default="gorodtx/selection_translator_anki")
    release_manifest.add_argument("--release-tag", required=True)
    release_manifest.add_argument("--assets-dir", required=True)
    release_manifest.add_argument(
        "--install-script", help="required for legacy releases"
    )
    release_manifest.add_argument("--db-lock", required=True)
    release_manifest.add_argument("--out-file", required=True)
    release_manifest.set_defaults(func=cmd_build_release_manifest)

    macos_version = sub.add_parser("macos-version")
    macos_version.add_argument("tag")
    macos_version.set_defaults(func=cmd_macos_version)

    verify_release = sub.add_parser("verify-db-release")
    verify_release.add_argument("--db-lock", required=True)
    verify_release.set_defaults(func=cmd_verify_db_release)

    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(sys.argv[1:] if argv is None else argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
