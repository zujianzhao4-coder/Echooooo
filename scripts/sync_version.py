#!/usr/bin/env python3
"""Synchronize the Echooooo release version from root VERSION across all platforms."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")


def read_version() -> tuple[str, str]:
    version_file = REPO_ROOT / "VERSION"
    if not version_file.is_file():
        raise FileNotFoundError(f"Missing VERSION file at {version_file}")
    version = version_file.read_text(encoding="utf-8").strip()
    match = SEMVER_RE.match(version)
    if not match:
        raise ValueError(f"Invalid semantic version in VERSION: {version!r}")
    major, minor, patch = (int(g) for g in match.groups())
    if minor < 10 and patch < 10:
        build = str(major * 100 + minor * 10 + patch)
    else:
        build = f"{major}{minor:02d}{patch:02d}"
    return version, build


def _apply_text(path: Path, new_text: str, check_only: bool, changed: list[str]) -> None:
    old_text = path.read_text(encoding="utf-8")
    if old_text != new_text:
        rel = str(path.relative_to(REPO_ROOT))
        changed.append(rel)
        if not check_only:
            path.write_text(new_text, encoding="utf-8")


def sync_backend_init(version: str, check_only: bool, changed: list[str]) -> None:
    path = REPO_ROOT / "backend" / "__init__.py"
    text = path.read_text(encoding="utf-8")
    updated, count = re.subn(
        r'(__version__\s*=\s*")[^"]+(")',
        rf'\g<1>{version}\g<2>',
        text,
    )
    if count == 0:
        raise RuntimeError(f"Could not find __version__ assignment in {path}")
    _apply_text(path, updated, check_only, changed)


def sync_ios_project_yml(version: str, build: str, check_only: bool, changed: list[str]) -> None:
    path = REPO_ROOT / "ios" / "project.yml"
    text = path.read_text(encoding="utf-8")
    updated, c1 = re.subn(
        r'(MARKETING_VERSION:\s*")[^"]+(")',
        rf'\g<1>{version}\g<2>',
        text,
    )
    updated, c2 = re.subn(
        r'(CURRENT_PROJECT_VERSION:\s*")[^"]+(")',
        rf'\g<1>{build}\g<2>',
        updated,
    )
    if c1 == 0 or c2 == 0:
        raise RuntimeError(f"Could not find MARKETING_VERSION/CURRENT_PROJECT_VERSION in {path}")
    _apply_text(path, updated, check_only, changed)


def sync_ios_pbxproj(version: str, build: str, check_only: bool, changed: list[str]) -> None:
    path = REPO_ROOT / "ios" / "EchoBean.xcodeproj" / "project.pbxproj"
    text = path.read_text(encoding="utf-8")
    updated, c1 = re.subn(
        r"(MARKETING_VERSION\s*=\s*)[^;]+(;)",
        rf"\g<1>{version}\g<2>",
        text,
    )
    updated, c2 = re.subn(
        r"(CURRENT_PROJECT_VERSION\s*=\s*)[^;]+(;)",
        rf"\g<1>{build}\g<2>",
        updated,
    )
    if c1 == 0 or c2 == 0:
        raise RuntimeError(f"Could not find MARKETING_VERSION/CURRENT_PROJECT_VERSION in {path}")
    _apply_text(path, updated, check_only, changed)


def sync_flasher_manifest(version: str, check_only: bool, changed: list[str]) -> None:
    path = REPO_ROOT / "docs" / "flasher" / "manifest-folotoy.json"
    data = json.loads(path.read_text(encoding="utf-8"))
    data["version"] = version
    updated = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    _apply_text(path, updated, check_only, changed)


def sync_flasher_html(version: str, check_only: bool, changed: list[str]) -> None:
    path = REPO_ROOT / "docs" / "flasher" / "index.html"
    text = path.read_text(encoding="utf-8")
    updated, count = re.subn(
        r"(<strong>v)\d+\.\d+\.\d+( · 0x0</strong>)",
        rf"\g<1>{version}\g<2>",
        text,
    )
    if count == 0:
        raise RuntimeError(f"Could not find firmware version badge in {path}")
    _apply_text(path, updated, check_only, changed)


def sync_sidestore_source(version: str, build: str, check_only: bool, changed: list[str]) -> None:
    path = REPO_ROOT / "docs" / "sidestore-source.json"
    if not path.is_file():
        return
    data = json.loads(path.read_text(encoding="utf-8"))
    apps = data.get("apps", [])
    if apps and isinstance(apps[0], dict):
        versions = apps[0].get("versions", [])
        if versions and isinstance(versions[0], dict):
            versions[0]["version"] = version
            versions[0]["buildVersion"] = build
            url = versions[0].get("downloadURL", "")
            if isinstance(url, str):
                versions[0]["downloadURL"] = re.sub(
                    r"/releases/download/v\d+\.\d+\.\d+/",
                    f"/releases/download/v{version}/",
                    url,
                )
    updated = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    _apply_text(path, updated, check_only, changed)


def sync_homebrew_cask(version: str, check_only: bool, changed: list[str]) -> None:
    path = REPO_ROOT / "packaging" / "homebrew" / "echooooo.rb"
    if not path.is_file():
        return
    text = path.read_text(encoding="utf-8")
    updated, count = re.subn(
        r'(\bversion\s+")[^"]+(")',
        rf'\g<1>{version}\g<2>',
        text,
        count=1,
    )
    if count > 0:
        _apply_text(path, updated, check_only, changed)


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync Echooooo version from root VERSION file.")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify version parity without modifying files (exit 1 if out of sync).",
    )
    parser.add_argument(
        "--skip-backend",
        action="store_true",
        help="Skip updating backend/__init__.py.",
    )
    args = parser.parse_args()

    version, build = read_version()
    changed: list[str] = []

    if not args.skip_backend:
        sync_backend_init(version, args.check, changed)
    sync_ios_project_yml(version, build, args.check, changed)
    sync_ios_pbxproj(version, build, args.check, changed)
    sync_flasher_manifest(version, args.check, changed)
    sync_flasher_html(version, args.check, changed)
    sync_sidestore_source(version, build, args.check, changed)
    sync_homebrew_cask(version, args.check, changed)

    if args.check:
        if changed:
            print(f"Version drift detected (expected {version} / build {build}):", file=sys.stderr)
            for rel in changed:
                print(f"  - {rel}", file=sys.stderr)
            return 1
        print(f"All checked files match VERSION {version} (build {build}).")
        return 0

    if changed:
        print(f"Synchronized version {version} (build {build}) into {len(changed)} file(s):")
        for rel in changed:
            print(f"  - {rel}")
    else:
        print(f"All targets already synchronized at version {version} (build {build}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
