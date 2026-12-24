#!/usr/bin/env python3
"""Verify multi-platform release readiness for Echooooo (iOS, watchOS, macOS, firmware)."""

from __future__ import annotations

import base64
import json
import plistlib
import py_compile
import re
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
LOCAL_USER_PATH_RE = re.compile(r"/Users/[A-Za-z0-9._-]+")


def compute_build_number(version: str) -> str:
    """Compute a strictly monotonic integer build number: MAJOR*10000 + MINOR*100 + PATCH."""
    match = SEMVER_RE.match(version.strip())
    if not match:
        raise ValueError(f"Invalid semantic version: {version!r}")
    major, minor, patch = (int(g) for g in match.groups())
    if minor >= 100 or patch >= 100:
        raise ValueError(f"Minor/patch version must be < 100 for monotonic build encoding: {version!r}")
    return str(major * 10000 + minor * 100 + patch)


def inspect_png(path: Path) -> tuple[int, int, int, bool]:
    """Return (width, height, color_type, has_trns_chunk) using pure Python stdlib."""
    data = path.read_bytes()
    if len(data) < 33 or data[:8] != PNG_SIGNATURE:
        raise ValueError("not a valid PNG file")

    offset = 8
    width = height = color_type = -1
    has_trns = False

    while offset + 8 <= len(data):
        chunk_len = struct.unpack(">I", data[offset : offset + 4])[0]
        chunk_type = data[offset + 4 : offset + 8]
        chunk_data_start = offset + 8
        chunk_data_end = chunk_data_start + chunk_len
        if chunk_data_end + 4 > len(data):
            raise ValueError("truncated PNG chunk")

        if chunk_type == b"IHDR":
            if chunk_len < 13:
                raise ValueError("invalid IHDR chunk length")
            width, height, _bit_depth, color_type = struct.unpack(
                ">IIBB", data[chunk_data_start : chunk_data_start + 10]
            )
        elif chunk_type == b"tRNS":
            has_trns = True
        elif chunk_type == b"IEND":
            break

        offset = chunk_data_end + 4

    if width < 0 or height < 0:
        raise ValueError("missing IHDR chunk")
    return width, height, color_type, has_trns


class ReadinessChecker:
    def __init__(self) -> None:
        self.passed: list[str] = []
        self.failed: list[str] = []

    def ok(self, label: str, detail: str = "") -> None:
        msg = f"[PASS] {label}" + (f" — {detail}" if detail else "")
        self.passed.append(msg)
        print(msg)

    def fail(self, label: str, detail: str) -> None:
        msg = f"[FAIL] {label} — {detail}"
        self.failed.append(msg)
        print(msg, file=sys.stderr)

    def check_versions(self) -> None:
        version_file = REPO_ROOT / "VERSION"
        if not version_file.is_file():
            self.fail("VERSION", "root VERSION file is missing")
            return

        version = version_file.read_text(encoding="utf-8").strip()
        if not SEMVER_RE.match(version):
            self.fail("VERSION", f"invalid semver format: {version!r}")
            return

        build = compute_build_number(version)
        self.ok("VERSION", f"{version} (build {build})")

        # backend/__init__.py
        backend_init = REPO_ROOT / "backend" / "__init__.py"
        if not backend_init.is_file():
            self.fail("Version parity (backend/__init__.py)", "file missing")
        else:
            m = re.search(r'__version__\s*=\s*"([^"]+)"', backend_init.read_text(encoding="utf-8"))
            actual = m.group(1) if m else "<missing>"
            if actual == version:
                self.ok("Version parity (backend/__init__.py)", actual)
            else:
                self.fail(
                    "Version parity (backend/__init__.py)",
                    f"expected {version}, found {actual}",
                )

        # ios/project.yml
        proj_yml = REPO_ROOT / "ios" / "project.yml"
        if not proj_yml.is_file():
            self.fail("Version parity (ios/project.yml)", "file missing")
        else:
            yml_text = proj_yml.read_text(encoding="utf-8")
            mk_vals = re.findall(r'MARKETING_VERSION:\s*"([^"]+)"', yml_text)
            bv_vals = re.findall(r'CURRENT_PROJECT_VERSION:\s*"([^"]+)"', yml_text)
            if mk_vals and bv_vals and set(mk_vals) == {version} and set(bv_vals) == {build}:
                self.ok("Version parity (ios/project.yml)", f"{version} / {build}")
            else:
                self.fail(
                    "Version parity (ios/project.yml)",
                    f"expected {version}/{build}, found MARKETING_VERSION={mk_vals}, CURRENT_PROJECT_VERSION={bv_vals}",
                )

        # ios/EchoBean.xcodeproj/project.pbxproj
        pbxproj = REPO_ROOT / "ios" / "EchoBean.xcodeproj" / "project.pbxproj"
        if not pbxproj.is_file():
            self.fail("Version parity (project.pbxproj)", "file missing")
        else:
            pbx_text = pbxproj.read_text(encoding="utf-8")
            mk_vals = re.findall(r"MARKETING_VERSION\s*=\s*([^;]+);", pbx_text)
            bv_vals = re.findall(r"CURRENT_PROJECT_VERSION\s*=\s*([^;]+);", pbx_text)
            if mk_vals and bv_vals and set(mk_vals) == {version} and set(bv_vals) == {build}:
                self.ok("Version parity (project.pbxproj)", f"{version} / {build} ({len(mk_vals)} configs)")
            else:
                self.fail(
                    "Version parity (project.pbxproj)",
                    f"expected {version}/{build}, found MARKETING_VERSION={mk_vals}, CURRENT_PROJECT_VERSION={bv_vals}",
                )

        # pyproject.toml
        pyproject = REPO_ROOT / "pyproject.toml"
        if pyproject.is_file():
            m = re.search(r'^version\s*=\s*"([^"]+)"', pyproject.read_text(encoding="utf-8"), re.MULTILINE)
            actual = m.group(1) if m else "<missing>"
            if actual == version:
                self.ok("Version parity (pyproject.toml)", actual)
            else:
                self.fail("Version parity (pyproject.toml)", f"expected {version}, found {actual}")

        # docs/flasher/manifest-*.json (FoloToy + all DIY boards)
        flasher_manifests = sorted((REPO_ROOT / "docs" / "flasher").glob("manifest-*.json"))
        if not flasher_manifests:
            self.fail("Version parity (docs/flasher/manifest-*.json)", "no manifests found")
        else:
            mismatched = []
            for mf in flasher_manifests:
                try:
                    m_ver = json.loads(mf.read_text(encoding="utf-8")).get("version")
                except Exception as exc:
                    mismatched.append(f"{mf.name}: invalid JSON ({exc})")
                    continue
                if m_ver != version:
                    mismatched.append(f"{mf.name}={m_ver!r}")
            if not mismatched:
                self.ok("Version parity (docs/flasher/manifest-*.json)", f"{version} ({len(flasher_manifests)} manifests)")
            else:
                self.fail("Version parity (docs/flasher/manifest-*.json)", f"expected {version}, mismatched: {', '.join(mismatched)}")

        # docs/sidestore-source.json
        sidestore = REPO_ROOT / "docs" / "sidestore-source.json"
        if sidestore.is_file():
            try:
                ss = json.loads(sidestore.read_text(encoding="utf-8"))
                v0 = ss["apps"][0]["versions"][0]
                ss_ver, ss_build = v0.get("version"), v0.get("buildVersion")
            except Exception as exc:
                self.fail("Version parity (docs/sidestore-source.json)", f"invalid JSON: {exc}")
            else:
                if ss_ver == version and str(ss_build) == build:
                    self.ok("Version parity (docs/sidestore-source.json)", f"{ss_ver} / {ss_build}")
                else:
                    self.fail("Version parity (docs/sidestore-source.json)", f"expected {version}/{build}, found {ss_ver}/{ss_build}")

        # packaging/homebrew/echooooo.rb
        cask = REPO_ROOT / "packaging" / "homebrew" / "echooooo.rb"
        if cask.is_file():
            m = re.search(r'\bversion\s+"([^"]+)"', cask.read_text(encoding="utf-8"))
            actual = m.group(1) if m else "<missing>"
            if actual == version:
                self.ok("Version parity (packaging/homebrew/echooooo.rb)", actual)
            else:
                self.fail("Version parity (packaging/homebrew/echooooo.rb)", f"expected {version}, found {actual}")

        # docs/flasher/index.html
        flasher_html = REPO_ROOT / "docs" / "flasher" / "index.html"
        if flasher_html.is_file():
            html_text = flasher_html.read_text(encoding="utf-8")
            expected_badge = f"<strong>v{version} · 0x0</strong>"
            if expected_badge in html_text:
                self.ok("Version parity (docs/flasher/index.html)", f"v{version}")
            else:
                self.fail(
                    "Version parity (docs/flasher/index.html)",
                    f"missing badge {expected_badge!r}",
                )

    def check_app_icons(self) -> None:
        targets = [
            ("iOS AppIcon", REPO_ROOT / "ios" / "EchoBean" / "Assets.xcassets" / "AppIcon.appiconset"),
            ("watchOS AppIcon", REPO_ROOT / "ios" / "EchoBeanWatch" / "Assets.xcassets" / "AppIcon.appiconset"),
        ]
        for label, iconset_dir in targets:
            png_path = iconset_dir / "AppIcon-1024.png"
            contents_path = iconset_dir / "Contents.json"
            if not png_path.is_file():
                self.fail(label, f"missing {png_path.relative_to(REPO_ROOT)}")
                continue
            try:
                w, h, color_type, has_trns = inspect_png(png_path)
            except Exception as exc:
                self.fail(label, f"failed to inspect PNG: {exc}")
                continue
            if (w, h) != (1024, 1024):
                self.fail(label, f"expected 1024x1024, got {w}x{h}")
                continue
            if color_type != 2 or has_trns:
                self.fail(
                    label,
                    f"must be opaque RGB (color_type=2, no tRNS), got color_type={color_type}, has_trns={has_trns}",
                )
                continue
            if not contents_path.is_file():
                self.fail(label, f"missing {contents_path.relative_to(REPO_ROOT)}")
                continue
            try:
                contents = json.loads(contents_path.read_text(encoding="utf-8"))
                filenames = [img.get("filename") for img in contents.get("images", []) if isinstance(img, dict)]
            except Exception as exc:
                self.fail(label, f"invalid Contents.json: {exc}")
                continue
            if "AppIcon-1024.png" not in filenames:
                self.fail(label, f"Contents.json does not reference AppIcon-1024.png (found {filenames})")
                continue
            self.ok(label, "1024x1024 opaque RGB PNG referenced in Contents.json")

    def check_privacy_manifests(self) -> None:
        manifests = [
            (
                "iOS PrivacyInfo.xcprivacy",
                REPO_ROOT / "ios" / "EchoBean" / "PrivacyInfo.xcprivacy",
                {"CA92.1", "35F9.1", "C617.1"},
            ),
            (
                "watchOS PrivacyInfo.xcprivacy",
                REPO_ROOT / "ios" / "EchoBeanWatch" / "PrivacyInfo.xcprivacy",
                {"CA92.1", "C617.1"},
            ),
            (
                "iOS Widget PrivacyInfo.xcprivacy",
                REPO_ROOT / "ios" / "EchoBeanWidget" / "PrivacyInfo.xcprivacy",
                {"CA92.1", "C617.1"},
            ),
            (
                "macOS PrivacyInfo.xcprivacy",
                REPO_ROOT / "mac-app" / "EchoBeanMac" / "Resources" / "PrivacyInfo.xcprivacy",
                {"CA92.1", "C617.1"},
            ),
        ]
        for label, path, expected_reasons in manifests:
            if not path.is_file():
                self.fail(label, f"missing {path.relative_to(REPO_ROOT)}")
                continue
            try:
                data = plistlib.loads(path.read_bytes())
            except Exception as exc:
                self.fail(label, f"invalid XML plist: {exc}")
                continue
            if data.get("NSPrivacyTracking") is not False:
                self.fail(label, "NSPrivacyTracking must be false")
                continue
            reasons: set[str] = set()
            for entry in data.get("NSPrivacyAccessedAPITypes", []):
                if isinstance(entry, dict):
                    reasons.update(entry.get("NSPrivacyAccessedAPITypeReasons", []))
            missing = expected_reasons - reasons
            if missing:
                self.fail(label, f"missing required API reasons: {sorted(missing)}")
                continue
            self.ok(label, f"valid XML plist (reasons: {', '.join(sorted(reasons))})")

        pbxproj = REPO_ROOT / "ios" / "EchoBean.xcodeproj" / "project.pbxproj"
        if pbxproj.is_file():
            text = pbxproj.read_text(encoding="utf-8")
            reg_count = len(re.findall(r"PrivacyInfo\.xcprivacy in Resources", text))
            if reg_count >= 6:  # 3 in PBXBuildFile + 3 in PBXResourcesBuildPhase
                self.ok("Xcode PrivacyInfo registration", "registered in EchoBean, EchoBeanWatch & EchoBeanWidget Resources")
            else:
                self.fail(
                    "Xcode PrivacyInfo registration",
                    f"expected PrivacyInfo.xcprivacy registered in all 3 targets (matches={reg_count})",
                )

    def check_plists_and_build_script(self) -> None:
        # iOS Info.plist
        ios_plist_path = REPO_ROOT / "ios" / "EchoBean" / "Info.plist"
        try:
            ios_plist = plistlib.loads(ios_plist_path.read_bytes())
        except Exception as exc:
            self.fail("iOS Info.plist", f"cannot parse: {exc}")
        else:
            errors = []
            if ios_plist.get("ITSAppUsesNonExemptEncryption") is not False:
                errors.append("ITSAppUsesNonExemptEncryption must be false")
            if ios_plist.get("CFBundleShortVersionString") != "$(MARKETING_VERSION)":
                errors.append("CFBundleShortVersionString must be $(MARKETING_VERSION)")
            if ios_plist.get("CFBundleVersion") != "$(CURRENT_PROJECT_VERSION)":
                errors.append("CFBundleVersion must be $(CURRENT_PROJECT_VERSION)")
            ats = ios_plist.get("NSAppTransportSecurity", {})
            if not isinstance(ats, dict):
                errors.append("NSAppTransportSecurity missing or invalid")
            else:
                if "NSAllowsArbitraryLoads" in ats:
                    errors.append("NSAllowsArbitraryLoads must not be present")
                if ats.get("NSAllowsLocalNetworking") is not True:
                    errors.append("NSAllowsLocalNetworking must be true")
            if errors:
                self.fail("iOS Info.plist", "; ".join(errors))
            else:
                self.ok("iOS Info.plist", "dynamic version, ITSAppUsesNonExemptEncryption=false, strict ATS")

        # Watch Info.plist
        watch_plist_path = REPO_ROOT / "ios" / "EchoBeanWatch" / "Info.plist"
        try:
            watch_plist = plistlib.loads(watch_plist_path.read_bytes())
        except Exception as exc:
            self.fail("watchOS Info.plist", f"cannot parse: {exc}")
        else:
            errors = []
            if watch_plist.get("ITSAppUsesNonExemptEncryption") is not False:
                errors.append("ITSAppUsesNonExemptEncryption must be false")
            if watch_plist.get("WKRunsIndependentlyOfCompanionApp") is not True:
                errors.append("WKRunsIndependentlyOfCompanionApp must be true")
            if watch_plist.get("CFBundleShortVersionString") != "$(MARKETING_VERSION)":
                errors.append("CFBundleShortVersionString must be $(MARKETING_VERSION)")
            if watch_plist.get("CFBundleVersion") != "$(CURRENT_PROJECT_VERSION)":
                errors.append("CFBundleVersion must be $(CURRENT_PROJECT_VERSION)")
            if errors:
                self.fail("watchOS Info.plist", "; ".join(errors))
            else:
                self.ok("watchOS Info.plist", "dynamic version, independent watch app, export compliance")

        # Widget Info.plist
        widget_plist_path = REPO_ROOT / "ios" / "EchoBeanWidget" / "Info.plist"
        try:
            widget_plist = plistlib.loads(widget_plist_path.read_bytes())
        except Exception as exc:
            self.fail("iOS Widget Info.plist", f"cannot parse: {exc}")
        else:
            errors = []
            if widget_plist.get("ITSAppUsesNonExemptEncryption") is not False:
                errors.append("ITSAppUsesNonExemptEncryption must be false")
            if widget_plist.get("CFBundleShortVersionString") != "$(MARKETING_VERSION)":
                errors.append("CFBundleShortVersionString must be $(MARKETING_VERSION)")
            if widget_plist.get("CFBundleVersion") != "$(CURRENT_PROJECT_VERSION)":
                errors.append("CFBundleVersion must be $(CURRENT_PROJECT_VERSION)")
            ext = widget_plist.get("NSExtension", {})
            if not isinstance(ext, dict) or ext.get("NSExtensionPointIdentifier") != "com.apple.widgetkit-extension":
                errors.append("NSExtensionPointIdentifier must be com.apple.widgetkit-extension")
            if errors:
                self.fail("iOS Widget Info.plist", "; ".join(errors))
            else:
                self.ok("iOS Widget Info.plist", "dynamic version, WidgetKit extension, export compliance")

        # mac-app/build_app.sh checks
        build_app_path = REPO_ROOT / "mac-app" / "build_app.sh"
        if not build_app_path.is_file():
            self.fail("mac-app/build_app.sh", "file missing")
        else:
            text = build_app_path.read_text(encoding="utf-8")
            if re.search(r"<key>ITSAppUsesNonExemptEncryption</key>\s*<false/>", text):
                self.ok("macOS export compliance (build_app.sh)", "ITSAppUsesNonExemptEncryption=false")
            else:
                self.fail("macOS export compliance (build_app.sh)", "missing ITSAppUsesNonExemptEncryption=false")

            if re.search(r"<key>NSBonjourServices</key>\s*<array>\s*<string>_echobean\._tcp</string>\s*</array>", text):
                self.ok("macOS Bonjour declaration (build_app.sh)", "NSBonjourServices includes _echobean._tcp")
            else:
                self.fail("macOS Bonjour declaration (build_app.sh)", "missing NSBonjourServices with _echobean._tcp")

        # Entitlements & ExportOptions plists
        extra_plists = [
            REPO_ROOT / "mac-app" / "entitlements" / "EchoBeanMac.entitlements",
            REPO_ROOT / "mac-app" / "entitlements" / "BackendRuntime.entitlements",
            REPO_ROOT / "ios" / "ExportOptions-AppStore.plist",
        ]
        for p in extra_plists:
            rel = str(p.relative_to(REPO_ROOT))
            if not p.is_file():
                self.fail(f"Plist ({rel})", "file missing")
                continue
            try:
                plistlib.loads(p.read_bytes())
            except Exception as exc:
                self.fail(f"Plist ({rel})", f"invalid XML plist: {exc}")
            else:
                self.ok(f"Plist ({rel})", "valid XML plist")

    def check_shared_schemes(self) -> None:
        schemes_dir = REPO_ROOT / "ios" / "EchoBean.xcodeproj" / "xcshareddata" / "xcschemes"
        for name in ("EchoBean.xcscheme", "EchoBeanWatch.xcscheme"):
            path = schemes_dir / name
            if not path.is_file():
                self.fail(f"Shared scheme ({name})", f"missing {path.relative_to(REPO_ROOT)}")
                continue
            try:
                ET.fromstring(path.read_text(encoding="utf-8"))
            except Exception as exc:
                self.fail(f"Shared scheme ({name})", f"invalid XML: {exc}")
            else:
                self.ok(f"Shared scheme ({name})", "present and valid XML")

    def check_no_hardcoded_user_paths(self) -> None:
        try:
            tracked = subprocess.check_output(
                ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
                cwd=REPO_ROOT,
                text=True,
            ).splitlines()
        except Exception as exc:
            self.fail("Hardcoded local path scan", f"git ls-files failed: {exc}")
            return

        leaks: list[str] = []
        for rel in tracked:
            p = REPO_ROOT / rel
            if not p.is_file():
                continue
            raw = p.read_bytes()
            if b"\x00" in raw:
                continue
            text = raw.decode("utf-8", errors="replace")
            for lineno, line in enumerate(text.splitlines(), 1):
                m = LOCAL_USER_PATH_RE.search(line)
                if m:
                    leaks.append(f"{rel}:{lineno}: {m.group(0)}")

        if leaks:
            self.fail("Hardcoded local path scan", f"{len(leaks)} leak(s): " + ", ".join(leaks[:5]))
        else:
            self.ok("Hardcoded local path scan", f"0 leaks across {len(tracked)} files")

    def check_macos_ota_security(self) -> None:
        # 1. Verify scripts/release_mac_update.py exists & compiles cleanly
        publisher_script = REPO_ROOT / "scripts" / "release_mac_update.py"
        if not publisher_script.is_file():
            self.fail("macOS OTA publisher script", "missing scripts/release_mac_update.py")
        else:
            try:
                py_compile.compile(str(publisher_script), doraise=True)
            except Exception as exc:
                self.fail("macOS OTA publisher script", f"syntax error: {exc}")
            else:
                self.ok("macOS OTA publisher script", "scripts/release_mac_update.py present and valid syntax")

        # 2. Verify pinned Ed25519 public key is valid 32-byte non-placeholder Base64
        trust_anchor = REPO_ROOT / "mac-app" / "EchoBeanMac" / "Sources" / "EchoUpdater" / "UpdateTrustAnchor.swift"
        if not trust_anchor.is_file():
            self.fail("macOS OTA Ed25519 trust anchor", "missing UpdateTrustAnchor.swift")
        else:
            anchor_text = trust_anchor.read_text(encoding="utf-8")
            m = re.search(r'pinnedPublicKeyBase64\s*=\s*"([^"]+)"', anchor_text)
            if not m:
                self.fail("macOS OTA Ed25519 trust anchor", "pinnedPublicKeyBase64 assignment missing")
            else:
                raw_b64 = m.group(1).strip()
                try:
                    decoded = base64.b64decode(raw_b64, validate=True)
                except Exception as exc:
                    self.fail("macOS OTA Ed25519 trust anchor", f"invalid Base64 public key: {exc}")
                else:
                    if len(decoded) != 32 or all(b == 0 for b in decoded):
                        self.fail(
                            "macOS OTA Ed25519 trust anchor",
                            f"public key must be non-zero 32 bytes (got {len(decoded)} bytes); run scripts/release_mac_update.py --init-keys",
                        )
                    else:
                        self.ok("macOS OTA Ed25519 trust anchor", f"valid 32-byte pinned public key ({raw_b64[:12]}...)")

            # 3. Verify all default feed URLs in UpdateTrustAnchor.swift are strictly HTTPS
            feed_urls = re.findall(r'"(https?://[^"]+latest-mac\.json[^"]*)"', anchor_text)
            insecure = [u for u in feed_urls if not u.startswith("https://")]
            if not feed_urls:
                self.fail("macOS OTA default feed URLs", "no default latest-mac.json feed URL found")
            elif insecure:
                self.fail("macOS OTA default feed URLs", f"non-HTTPS default feed URL(s): {insecure}")
            else:
                self.ok("macOS OTA default feed URLs", f"{len(feed_urls)} HTTPS feed URL(s) verified")

        # 4. Scan repo for any accidentally tracked/unignored private keys
        try:
            repo_files = subprocess.check_output(
                ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
                cwd=REPO_ROOT,
                text=True,
            ).splitlines()
        except Exception as exc:
            self.fail("Private key leak scan", f"git ls-files failed: {exc}")
            return

        pem_private_re = re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----")
        forbidden_name_re = re.compile(r"(^|/)release_ed25519\.key$", re.IGNORECASE)
        key_leaks: list[str] = []
        for rel in repo_files:
            if forbidden_name_re.search(rel):
                key_leaks.append(f"{rel}: forbidden Ed25519 private key file")
                continue
            p = REPO_ROOT / rel
            if not p.is_file():
                continue
            raw = p.read_bytes()
            if b"\x00" in raw:
                continue
            text = raw.decode("utf-8", errors="replace")
            for lineno, line in enumerate(text.splitlines(), 1):
                if pem_private_re.search(line):
                    # Allow regex detector patterns themselves in CI/readiness/tests
                    if rel in {
                        ".github/workflows/ci.yml",
                        "scripts/verify_release_readiness.py",
                        "scripts/release_mac_update.py",
                    } or rel.startswith("tests/"):
                        continue
                    key_leaks.append(f"{rel}:{lineno}: private key PEM header detected")

        if key_leaks:
            self.fail("Private key leak scan", f"{len(key_leaks)} leak(s): " + ", ".join(key_leaks[:5]))
        else:
            self.ok("Private key leak scan", f"0 private keys across {len(repo_files)} repo files")

    def run_all(self) -> int:
        self.check_versions()
        self.check_app_icons()
        self.check_privacy_manifests()
        self.check_plists_and_build_script()
        self.check_shared_schemes()
        self.check_no_hardcoded_user_paths()
        self.check_macos_ota_security()
        print(f"\nRelease readiness summary: {len(self.passed)} passed, {len(self.failed)} failed.")
        return 0 if not self.failed else 1


def main() -> int:
    return ReadinessChecker().run_all()


if __name__ == "__main__":
    raise SystemExit(main())
