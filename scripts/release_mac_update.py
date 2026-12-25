#!/usr/bin/env python3
"""Canonical Echooooo macOS OTA Release Publisher & Verifier.

Generates Ed25519 release signing keys (stored strictly outside the repo with 0600 permissions),
packages canonical Echooooo-macOS-arm64.zip via ditto, signs both the archive SHA-256 digest and
the canonical latest-mac.json manifest, emits Sparkle-compatible appcast.xml + SHA256SUMS.txt,
verifies every cryptographic and bundle invariant, and plans/publishes GitHub Releases.
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import email.utils
import functools
import hashlib
import http.server
import json
import os
import platform
import plistlib
import re
import shutil
import signal
import socketserver
import stat
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
TRUST_ANCHOR_PATH = (
    REPO_ROOT / "mac-app" / "EchoBeanMac" / "Sources" / "EchoUpdater" / "UpdateTrustAnchor.swift"
)
DEFAULT_KEY_PATH = Path.home() / ".config" / "echobean" / "release_ed25519.key"
DEFAULT_REPO_SLUG = "zujianzhao4-coder/Echooooo"
EXPECTED_BUNDLE_ID = "com.echobean.mac"
SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$")
PUBKEY_MARKER_RE = re.compile(
    r"(// ECHO_UPDATE_PUBLIC_KEY_BEGIN\n\s*public static let pinnedPublicKeyBase64 = \")([^\"]*)(\"\n\s*// ECHO_UPDATE_PUBLIC_KEY_END)"
)

# ASN.1 DER fixed prefixes for RFC 8410 Ed25519 keys (used by OpenSSL 3 fallback)
_ED25519_PKCS8_PREFIX = bytes.fromhex("302e020100300506032b657004220420")
_ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")


# ---------------------------------------------------------------------------
# Version & Changelog Helpers
# ---------------------------------------------------------------------------


def read_repo_version(version_override: str | None = None, build_override: int | None = None) -> tuple[str, int]:
    if version_override:
        version = version_override.strip()
    else:
        version_file = REPO_ROOT / "VERSION"
        if not version_file.is_file():
            raise FileNotFoundError(f"Missing VERSION file at {version_file}")
        version = version_file.read_text(encoding="utf-8").strip()

    match = SEMVER_RE.match(version)
    if not match:
        raise ValueError(f"Invalid semantic version: {version!r}")
    major, minor, patch = int(match.group(1)), int(match.group(2)), int(match.group(3))

    if build_override is not None:
        build = int(build_override)
    elif minor < 10 and patch < 10:
        build = major * 100 + minor * 10 + patch
    else:
        build = int(f"{major}{minor:02d}{patch:02d}")
    return version, build


def detect_github_repo_slug() -> str:
    env_slug = os.environ.get("ECHO_UPDATE_REPO_SLUG", "").strip()
    if env_slug and "/" in env_slug:
        return env_slug
    try:
        url = subprocess.check_output(
            ["git", "remote", "get-url", "origin"],
            cwd=REPO_ROOT,
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
        m = re.search(r"github\.com[:/]([^/]+/[^/.]+?)(?:\.git)?$", url)
        if m:
            return m.group(1)
    except Exception:
        pass
    return DEFAULT_REPO_SLUG


def _sanitize_highlight_line(raw: str) -> str:
    line = raw.strip()
    line = re.sub(r"^[-*•]\s*", "", line)
    line = re.sub(r"\*\*([^*]+)\*\*", r"\1", line)
    line = re.sub(r"`([^`]+)`", r"\1", line)
    line = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", line)
    # Strip short/long git hashes if accidentally present
    line = re.sub(r"\b[0-9a-f]{7,40}\b", "", line)
    line = re.sub(r"\s{2,}", " ", line).strip(" ：:;-")
    return line


def extract_release_notes(
    version: str,
    notes_file: Path | None = None,
    explicit_title: str | None = None,
    explicit_highlights: list[str] | None = None,
) -> tuple[str, list[str], str]:
    title = (explicit_title or f"Echooooo v{version} 体验更新").strip()
    highlights: list[str] = []
    notes_markdown = ""

    if notes_file is not None:
        notes_markdown = notes_file.read_text(encoding="utf-8").strip()
        for raw in notes_markdown.splitlines():
            s = raw.strip()
            if s.startswith("# ") and not explicit_title:
                title = s[2:].strip()
            elif s.startswith(("- ", "* ", "• ")):
                cleaned = _sanitize_highlight_line(s)
                if cleaned:
                    highlights.append(cleaned)
    else:
        changelog = REPO_ROOT / "CHANGELOG.md"
        if changelog.is_file():
            text = changelog.read_text(encoding="utf-8")
            sec_re = re.compile(
                rf"^##\s+\[{re.escape(version)}\][^\n]*\n(.*?)(?=^##\s+\[|\Z)",
                re.MULTILINE | re.DOTALL,
            )
            m = sec_re.search(text)
            if m:
                notes_markdown = m.group(1).strip()
                for raw in notes_markdown.splitlines():
                    s = raw.strip()
                    if s.startswith(("- ", "* ", "• ")):
                        cleaned = _sanitize_highlight_line(s)
                        if cleaned:
                            highlights.append(cleaned)

    if explicit_highlights:
        highlights = [_sanitize_highlight_line(item) for item in explicit_highlights if _sanitize_highlight_line(item)]

    if not highlights:
        highlights = [
            "新增 Mac 端应用内静默更新与 Ed25519 数字签名安全校验，无需再手动下载安装包",
            "录音与同步期间智能延迟重启，支持立即更新或退出时自动无感安装",
            "优化多镜像容灾下载速度与整体系统稳定性",
        ]

    if not notes_markdown:
        notes_markdown = "\n".join(f"- {h}" for h in highlights)

    return title, highlights[:6], notes_markdown


# ---------------------------------------------------------------------------
# Ed25519 Cryptographic Backend (cryptography primary + OpenSSL 3 fallback)
# ---------------------------------------------------------------------------


def _find_openssl3() -> str | None:
    candidates = [
        shutil.which("openssl"),
        "/opt/homebrew/bin/openssl",
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/bin/openssl",
        "/usr/bin/openssl",
    ]
    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen or not os.path.isfile(cand):
            continue
        seen.add(cand)
        try:
            ver = subprocess.check_output([cand, "version"], text=True, stderr=subprocess.DEVNULL).strip()
            if ver.startswith("OpenSSL 3."):
                return cand
        except Exception:
            continue
    return None


def _has_cryptography_ed25519() -> bool:
    try:
        from cryptography.hazmat.primitives.asymmetric import ed25519  # noqa: F401
        return True
    except Exception:
        return False


def _pem_wrap(label: str, der_bytes: bytes) -> str:
    b64 = base64.b64encode(der_bytes).decode("ascii")
    lines = [b64[i : i + 64] for i in range(0, len(b64), 64)]
    return f"-----BEGIN {label}-----\n" + "\n".join(lines) + f"\n-----END {label}-----\n"


def _pem_unwrap(pem_bytes: bytes) -> bytes:
    lines = [
        line.strip()
        for line in pem_bytes.decode("utf-8").splitlines()
        if line.strip() and not line.strip().startswith("-----")
    ]
    return base64.b64decode("".join(lines))


def generate_ed25519_keypair() -> tuple[bytes, bytes]:
    """Return (private_pkcs8_pem_bytes, raw_32byte_public_key)."""
    if _has_cryptography_ed25519():
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import ed25519

        priv = ed25519.Ed25519PrivateKey.generate()
        priv_pem = priv.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.PKCS8,
            encryption_algorithm=serialization.NoEncryption(),
        )
        pub_raw = priv.public_key().public_bytes(
            encoding=serialization.Encoding.Raw,
            format=serialization.PublicFormat.Raw,
        )
        return priv_pem, pub_raw

    openssl = _find_openssl3()
    if not openssl:
        raise RuntimeError("Neither Python 'cryptography' nor OpenSSL 3 is available for Ed25519 keygen.")

    with tempfile.TemporaryDirectory(prefix="echobean-ed25519-") as td:
        os.chmod(td, 0o700)
        priv_path = Path(td) / "priv.pem"
        pub_der_path = Path(td) / "pub.der"
        subprocess.run([openssl, "genpkey", "-algorithm", "ED25519", "-out", str(priv_path)], check=True)
        subprocess.run(
            [openssl, "pkey", "-in", str(priv_path), "-pubout", "-outform", "DER", "-out", str(pub_der_path)],
            check=True,
        )
        priv_pem = priv_path.read_bytes()
        pub_der = pub_der_path.read_bytes()
        if not pub_der.startswith(_ED25519_SPKI_PREFIX) or len(pub_der) != 44:
            raise RuntimeError("Unexpected Ed25519 SPKI DER output from OpenSSL")
        return priv_pem, pub_der[-32:]


def parse_private_key_input(raw_text: str) -> bytes:
    """Normalize PKCS#8 PEM, escaped-newline PEM, Base64-wrapped PEM, or Base64 raw 32-byte seed into PKCS#8 PEM bytes."""
    cleaned = raw_text.strip().replace("\\n", "\n")
    if "BEGIN PRIVATE KEY" in cleaned:
        return (cleaned + "\n").encode("utf-8")

    # Try Base64 decoding (either raw 32-byte seed, 48-byte PKCS#8 DER, or Base64-encoded PEM)
    decoded = base64.b64decode(cleaned)
    if b"BEGIN PRIVATE KEY" in decoded:
        return decoded
    if len(decoded) == 32:
        der = _ED25519_PKCS8_PREFIX + decoded
        return _pem_wrap("PRIVATE KEY", der).encode("utf-8")
    if len(decoded) == 48 and decoded.startswith(_ED25519_PKCS8_PREFIX):
        return _pem_wrap("PRIVATE KEY", decoded).encode("utf-8")
    raise ValueError("Unsupported Ed25519 private key format (expected PKCS#8 PEM or Base64 32-byte raw seed).")


def load_private_key_pem(key_path: Path | None = None) -> bytes:
    env_key = os.environ.get("ECHO_UPDATE_ED25519_PRIVATE_KEY", "").strip()
    if env_key:
        return parse_private_key_input(env_key)

    target = key_path or DEFAULT_KEY_PATH
    if not target.is_file():
        raise FileNotFoundError(
            f"Ed25519 private key not found at {target}. "
            "Run `python3 scripts/release_mac_update.py --init-keys` first or set ECHO_UPDATE_ED25519_PRIVATE_KEY."
        )
    return parse_private_key_input(target.read_text(encoding="utf-8"))


def _write_secret_file_0600(path: Path, data: bytes) -> None:
    """Atomically create/truncate a secret file with 0600 permissions (no TOCTOU window)."""
    fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, data)
    finally:
        os.close(fd)
    os.chmod(path, 0o600)


def derive_public_key_raw(private_pem: bytes) -> bytes:
    if _has_cryptography_ed25519():
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import ed25519

        priv = serialization.load_pem_private_key(private_pem, password=None)
        if not isinstance(priv, ed25519.Ed25519PrivateKey):
            raise ValueError("Loaded key is not an Ed25519 private key.")
        return priv.public_key().public_bytes(
            encoding=serialization.Encoding.Raw,
            format=serialization.PublicFormat.Raw,
        )

    openssl = _find_openssl3()
    if not openssl:
        raise RuntimeError("Neither Python 'cryptography' nor OpenSSL 3 is available.")
    with tempfile.TemporaryDirectory(prefix="echobean-ed25519-") as td:
        os.chmod(td, 0o700)
        priv_path = Path(td) / "priv.pem"
        pub_der_path = Path(td) / "pub.der"
        _write_secret_file_0600(priv_path, private_pem)
        subprocess.run(
            [openssl, "pkey", "-in", str(priv_path), "-pubout", "-outform", "DER", "-out", str(pub_der_path)],
            check=True,
        )
        pub_der = pub_der_path.read_bytes()
        if not pub_der.startswith(_ED25519_SPKI_PREFIX) or len(pub_der) != 44:
            raise RuntimeError("Unexpected Ed25519 SPKI DER length.")
        return pub_der[-32:]


def sign_ed25519(private_pem: bytes, message: bytes) -> bytes:
    if _has_cryptography_ed25519():
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import ed25519

        priv = serialization.load_pem_private_key(private_pem, password=None)
        if not isinstance(priv, ed25519.Ed25519PrivateKey):
            raise ValueError("Loaded key is not an Ed25519 private key.")
        return priv.sign(message)

    openssl = _find_openssl3()
    if not openssl:
        raise RuntimeError("Neither Python 'cryptography' nor OpenSSL 3 is available.")
    with tempfile.TemporaryDirectory(prefix="echobean-ed25519-") as td:
        os.chmod(td, 0o700)
        priv_path = Path(td) / "priv.pem"
        msg_path = Path(td) / "msg.bin"
        sig_path = Path(td) / "sig.bin"
        _write_secret_file_0600(priv_path, private_pem)
        msg_path.write_bytes(message)
        subprocess.run(
            [
                openssl,
                "pkeyutl",
                "-sign",
                "-inkey",
                str(priv_path),
                "-rawin",
                "-in",
                str(msg_path),
                "-out",
                str(sig_path),
            ],
            check=True,
        )
        return sig_path.read_bytes()


def verify_ed25519(public_key_raw: bytes, message: bytes, signature: bytes) -> bool:
    if len(public_key_raw) != 32 or len(signature) != 64:
        return False
    if _has_cryptography_ed25519():
        from cryptography.hazmat.primitives.asymmetric import ed25519

        pub = ed25519.Ed25519PublicKey.from_public_bytes(public_key_raw)
        try:
            pub.verify(signature, message)
            return True
        except Exception:
            return False

    openssl = _find_openssl3()
    if not openssl:
        raise RuntimeError("Neither Python 'cryptography' nor OpenSSL 3 is available.")
    with tempfile.TemporaryDirectory(prefix="echobean-ed25519-") as td:
        os.chmod(td, 0o700)
        pub_pem_path = Path(td) / "pub.pem"
        msg_path = Path(td) / "msg.bin"
        sig_path = Path(td) / "sig.bin"
        pub_pem_path.write_text(_pem_wrap("PUBLIC KEY", _ED25519_SPKI_PREFIX + public_key_raw), encoding="utf-8")
        msg_path.write_bytes(message)
        sig_path.write_bytes(signature)
        proc = subprocess.run(
            [
                openssl,
                "pkeyutl",
                "-verify",
                "-pubin",
                "-inkey",
                str(pub_pem_path),
                "-rawin",
                "-in",
                str(msg_path),
                "-sigfile",
                str(sig_path),
            ],
            capture_output=True,
        )
        return proc.returncode == 0


# ---------------------------------------------------------------------------
# Trust Anchor & Checksum Helpers
# ---------------------------------------------------------------------------


def read_embedded_public_key_base64(anchor_path: Path = TRUST_ANCHOR_PATH) -> str:
    text = anchor_path.read_text(encoding="utf-8")
    m = PUBKEY_MARKER_RE.search(text)
    if not m:
        raise RuntimeError(f"Could not find ECHO_UPDATE_PUBLIC_KEY markers in {anchor_path}")
    return m.group(2).strip()


def write_embedded_public_key_base64(pub_b64: str, anchor_path: Path = TRUST_ANCHOR_PATH) -> None:
    text = anchor_path.read_text(encoding="utf-8")
    updated, count = PUBKEY_MARKER_RE.subn(rf"\g<1>{pub_b64}\g<3>", text, count=1)
    if count != 1:
        raise RuntimeError(f"Failed to update pinnedPublicKeyBase64 in {anchor_path}")
    anchor_path.write_text(updated, encoding="utf-8")


def sha256_file(path: Path) -> bytes:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1_048_576)
            if not chunk:
                break
            h.update(chunk)
    return h.digest()


def _build_appcast_xml(manifest: dict[str, Any], repo_slug: str) -> str:
    version = manifest["version"]
    build = manifest["build"]
    min_macos = manifest["min_macos"]
    title = manifest["release_title"]
    highlights = manifest.get("highlights") or []
    asset = manifest["asset"]
    primary_url = asset["urls"][0]
    size_bytes = asset["size_bytes"]
    ed_sig = asset["ed25519_sig"]
    pub_iso = manifest["published_at"]

    try:
        parsed_dt = dt.datetime.fromisoformat(pub_iso.replace("Z", "+00:00"))
        if parsed_dt.tzinfo is None:
            parsed_dt = parsed_dt.replace(tzinfo=dt.timezone.utc)
    except ValueError:
        parsed_dt = dt.datetime.now(dt.timezone.utc)
    rfc2822_date = email.utils.format_datetime(parsed_dt.astimezone(dt.timezone.utc))

    def esc(val: str) -> str:
        return (
            val.replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
            .replace('"', "&quot;")
        )

    items_html = "".join(f"<li>{esc(line)}</li>" for line in highlights)
    description_html = f"<h3>{esc(title)}</h3><ul>{items_html}</ul>"

    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
        "  <channel>\n"
        "    <title>Echooooo macOS Updates</title>\n"
        f"    <link>https://github.com/{esc(repo_slug)}/releases</link>\n"
        "    <description>Official signed releases for Echooooo macOS.</description>\n"
        "    <language>zh-cn</language>\n"
        "    <item>\n"
        f"      <title>{esc(title)} (v{esc(version)})</title>\n"
        f"      <pubDate>{rfc2822_date}</pubDate>\n"
        f"      <sparkle:version>{build}</sparkle:version>\n"
        f"      <sparkle:shortVersionString>{esc(version)}</sparkle:shortVersionString>\n"
        f"      <sparkle:minimumSystemVersion>{esc(min_macos)}</sparkle:minimumSystemVersion>\n"
        f"      <description><![CDATA[{description_html}]]></description>\n"
        f'      <enclosure url="{esc(primary_url)}" '
        f'length="{size_bytes}" '
        f'type="application/octet-stream" '
        f'sparkle:edSignature="{esc(ed_sig)}" />\n'
        "    </item>\n"
        "  </channel>\n"
        "</rss>\n"
    )


# ---------------------------------------------------------------------------
# Subcommand Implementations
# ---------------------------------------------------------------------------


def cmd_init_keys(key_path: Path, force: bool, anchor_path: Path = TRUST_ANCHOR_PATH) -> int:
    key_path = key_path.expanduser()
    if key_path.exists() and not force:
        priv_pem = load_private_key_pem(key_path)
        pub_raw = derive_public_key_raw(priv_pem)
        pub_b64 = base64.b64encode(pub_raw).decode("ascii")
        write_embedded_public_key_base64(pub_b64, anchor_path=anchor_path)
        print(f"Existing Ed25519 private key preserved at {key_path} (permissions verified).")
        os.chmod(key_path, 0o600)
    else:
        key_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(key_path.parent, 0o700)
        except OSError:
            pass
        priv_pem, pub_raw = generate_ed25519_keypair()
        fd = os.open(str(key_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, priv_pem)
        finally:
            os.close(fd)
        os.chmod(key_path, 0o600)
        pub_b64 = base64.b64encode(pub_raw).decode("ascii")
        write_embedded_public_key_base64(pub_b64, anchor_path=anchor_path)
        print(f"Generated new Ed25519 release private key at {key_path} (chmod 0600).")

    # Self-test sign & verify round-trip without exposing private key
    probe = b"echooooo-ota-key-self-test"
    sig = sign_ed25519(priv_pem, probe)
    embedded_b64 = read_embedded_public_key_base64(anchor_path=anchor_path)
    embedded_raw = base64.b64decode(embedded_b64)
    if not verify_ed25519(embedded_raw, probe, sig):
        raise RuntimeError("Ed25519 key round-trip verification failed!")

    print(f"Embedded Ed25519 PUBLIC key (Base64): {embedded_b64}")
    print(f"Updated trust anchor: {anchor_path}")
    print("Keep the private key strictly outside git and back it up safely (and add it to GitHub Secret ECHO_UPDATE_ED25519_PRIVATE_KEY).")
    return 0


def normalize_team_identifier(raw: str | None) -> str | None:
    if raw is None:
        return None
    cleaned = raw.strip()
    if not cleaned or cleaned.lower() == "not set":
        return None
    return cleaned


def parse_codesign_details(output: str) -> dict[str, str | None]:
    authority: str | None = None
    team_id: str | None = None
    is_adhoc = False
    for raw_line in output.splitlines():
        line = raw_line.strip()
        if line.startswith("Authority=") and authority is None:
            authority = line[len("Authority="):].strip()
        elif line.startswith("TeamIdentifier="):
            team_id = normalize_team_identifier(line[len("TeamIdentifier="):])
        elif line == "Signature=adhoc":
            is_adhoc = True

    if is_adhoc and authority is None:
        mode = "adhoc"
    elif authority and authority.startswith("Developer ID Application:"):
        mode = "developer-id"
    elif authority and authority.startswith("Apple Development:"):
        mode = "apple-development"
    elif authority:
        mode = "custom"
    else:
        mode = "unsigned"

    return {
        "mode": mode,
        "team_identifier": team_id,
        "authority": authority,
    }


def inspect_app_codesign(app_bundle: Path) -> dict[str, str | None]:
    if platform.system() != "Darwin" or not Path("/usr/bin/codesign").is_file():
        return {"mode": "skipped", "team_identifier": None, "authority": None}
    proc = subprocess.run(
        ["/usr/bin/codesign", "-dvvv", str(app_bundle)],
        capture_output=True,
        text=True,
    )
    combined = f"{proc.stdout}\n{proc.stderr}"
    if proc.returncode != 0 and "Signature=" not in combined and "Authority=" not in combined:
        return {"mode": "unsigned", "team_identifier": None, "authority": None}
    return parse_codesign_details(combined)


def validate_team_id_transition(current_team_id: str | None, next_team_id: str | None) -> None:
    """Match UpdateSecurityVerifier.extractAndVerifyAppBundle TeamIdentifier rules."""
    expected = normalize_team_identifier(current_team_id)
    if expected is None:
        # Legacy ad-hoc install (TeamIdentifier=not set) may upgrade to any verified TeamID-signed build
        return
    actual = normalize_team_identifier(next_team_id)
    if actual != expected:
        raise ValueError(
            f"TeamIdentifier mismatch: expected {expected!r}, got {actual or 'not set'!r}"
        )


def package_app_zip(app_bundle: Path, zip_path: Path) -> None:
    if not app_bundle.is_dir():
        raise FileNotFoundError(f"App bundle not found: {app_bundle}")
    zip_path.parent.mkdir(parents=True, exist_ok=True)
    if zip_path.exists():
        zip_path.unlink()

    if platform.system() == "Darwin" and Path("/usr/bin/ditto").is_file():
        subprocess.run(
            ["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(app_bundle), str(zip_path)],
            check=True,
        )
    else:
        # Portable fallback for non-macOS CI unit tests (preserving Unix symlinks)
        with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for item in sorted(app_bundle.rglob("*")):
                arcname = Path(app_bundle.name) / item.relative_to(app_bundle)
                if item.is_symlink():
                    zi = zipfile.ZipInfo(arcname.as_posix())
                    zi.create_system = 3  # Unix
                    zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                    zf.writestr(zi, os.readlink(item))
                    continue
                if item.is_dir():
                    continue
                zf.write(item, arcname.as_posix())


def build_release_artifacts(
    *,
    out_dir: Path,
    app_bundle: Path | None = None,
    version_override: str | None = None,
    build_override: int | None = None,
    channel: str = "stable",
    min_macos: str = "14.0",
    critical: bool = False,
    notes_file: Path | None = None,
    release_title: str | None = None,
    highlights: list[str] | None = None,
    mirror_base_urls: list[str] | None = None,
    asset_urls_override: list[str] | None = None,
    skip_app_build: bool = False,
    skip_dmg: bool = False,
    sign_identity: str | None = None,
    adhoc: bool = False,
    notary_profile: str | None = None,
    key_path: Path | None = None,
    repo_slug: str | None = None,
) -> dict[str, Any]:
    out_dir = out_dir.resolve()
    updates_dir = out_dir / "updates"
    out_dir.mkdir(parents=True, exist_ok=True)
    updates_dir.mkdir(parents=True, exist_ok=True)

    version, build_num = read_repo_version(version_override=version_override, build_override=build_override)
    slug = repo_slug or detect_github_repo_slug()
    resolved_app = app_bundle.resolve() if app_bundle else (out_dir / "Echooooo.app")

    if not skip_app_build:
        if not skip_dmg:
            cmd = ["bash", str(REPO_ROOT / "mac-app" / "build_dmg.sh")]
            if adhoc:
                cmd.append("--adhoc")
            elif sign_identity:
                cmd += ["--sign-identity", sign_identity]
            if notary_profile:
                cmd += ["--notary-profile", notary_profile]
            cmd.append(str(out_dir / "Echooooo-macOS-arm64.dmg"))
            subprocess.run(cmd, cwd=REPO_ROOT, check=True)
            resolved_app = REPO_ROOT / "dist" / "Echooooo.app"
        else:
            cmd = ["bash", str(REPO_ROOT / "mac-app" / "build_app.sh"), "--standalone"]
            if adhoc:
                cmd.append("--adhoc")
            elif sign_identity:
                cmd += ["--sign-identity", sign_identity]
            cmd.append(str(resolved_app))
            subprocess.run(cmd, cwd=REPO_ROOT, check=True)

    if not resolved_app.is_dir():
        raise FileNotFoundError(f"Expected macOS app bundle at {resolved_app}")

    sign_info = inspect_app_codesign(resolved_app)
    print(
        f"[SIGNING] mode={sign_info['mode']} "
        f"TeamIdentifier={sign_info['team_identifier'] or 'not set'}"
    )

    # Verify Info.plist version aligns with target version before signing
    plist_path = resolved_app / "Contents" / "Info.plist"
    plist_data = plistlib.loads(plist_path.read_bytes())
    plist_ver = str(plist_data.get("CFBundleShortVersionString", "")).strip()
    plist_build = str(plist_data.get("CFBundleVersion", "")).strip()
    plist_bid = str(plist_data.get("CFBundleIdentifier", "")).strip()
    if plist_bid != EXPECTED_BUNDLE_ID:
        raise RuntimeError(f"Bundle ID mismatch: expected {EXPECTED_BUNDLE_ID}, got {plist_bid}")
    if plist_ver != version or plist_build != str(build_num):
        raise RuntimeError(
            f"App bundle Info.plist ({plist_ver} / {plist_build}) does not match target version ({version} / {build_num})"
        )

    zip_filename = "Echooooo-macOS-arm64.zip"
    zip_path = out_dir / zip_filename
    package_app_zip(resolved_app, zip_path)

    priv_pem = load_private_key_pem(key_path)
    zip_size = zip_path.stat().st_size
    zip_sha256_bytes = sha256_file(zip_path)
    zip_sha256_hex = zip_sha256_bytes.hex()
    zip_ed25519_sig = base64.b64encode(sign_ed25519(priv_pem, zip_sha256_bytes)).decode("ascii")

    title, parsed_highlights, notes_md = extract_release_notes(
        version=version,
        notes_file=notes_file,
        explicit_title=release_title,
        explicit_highlights=highlights,
    )

    if asset_urls_override:
        urls = [u.strip() for u in asset_urls_override if u.strip()]
    else:
        urls = [f"https://github.com/{slug}/releases/download/v{version}/{zip_filename}"]
        env_mirrors = [
            item.strip()
            for item in os.environ.get("ECHO_UPDATE_MIRROR_BASE_URL", "").split(",")
            if item.strip()
        ]
        for base in (mirror_base_urls or []) + env_mirrors:
            clean_base = base.rstrip("/")
            if not clean_base.lower().startswith("https://"):
                raise ValueError(f"Mirror base URL must use https:// (got {base!r})")
            mirror_url = f"{clean_base}/{zip_filename}"
            if mirror_url not in urls:
                urls.append(mirror_url)

    published_at = dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    manifest: dict[str, Any] = {
        "schema_version": 1,
        "version": version,
        "build": build_num,
        "channel": channel,
        "published_at": published_at,
        "min_macos": min_macos,
        "arch": "arm64",
        "critical": bool(critical),
        "release_title": title,
        "highlights": parsed_highlights,
        "notes_markdown": notes_md,
        "asset": {
            "filename": zip_filename,
            "size_bytes": zip_size,
            "sha256": zip_sha256_hex,
            "ed25519_sig": zip_ed25519_sig,
            "urls": urls,
        },
    }

    manifest_path = updates_dir / "latest-mac.json"
    manifest_sig_path = updates_dir / "latest-mac.json.sig"
    appcast_path = updates_dir / "appcast.xml"
    sums_path = updates_dir / "SHA256SUMS.txt"

    manifest_bytes = (json.dumps(manifest, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    manifest_path.write_bytes(manifest_bytes)

    manifest_sig_b64 = base64.b64encode(sign_ed25519(priv_pem, manifest_bytes)).decode("ascii")
    manifest_sig_path.write_text(manifest_sig_b64 + "\n", encoding="utf-8")

    appcast_xml = _build_appcast_xml(manifest, repo_slug=slug)
    appcast_path.write_text(appcast_xml, encoding="utf-8")

    # Emit SHA256SUMS.txt covering zip, optional dmg, and update metadata
    sum_targets: list[tuple[str, Path]] = [
        (zip_filename, zip_path),
    ]
    dmg_path = out_dir / "Echooooo-macOS-arm64.dmg"
    if dmg_path.is_file():
        dmg_sha = sha256_file(dmg_path).hex()
        (out_dir / f"{dmg_path.name}.sha256").write_text(f"{dmg_sha}  {dmg_path.name}\n", encoding="utf-8")
        sum_targets.append((dmg_path.name, dmg_path))
    sum_targets.extend(
        [
            ("latest-mac.json", manifest_path),
            ("latest-mac.json.sig", manifest_sig_path),
            ("appcast.xml", appcast_path),
        ]
    )
    sum_lines = [f"{sha256_file(path).hex()}  {label}" for label, path in sum_targets]
    sums_path.write_text("\n".join(sum_lines) + "\n", encoding="utf-8")

    print(f"[OK] Built & signed Echooooo macOS OTA release v{version} (build {build_num})")
    print(f"     Signing:  {sign_info['mode']} (TeamIdentifier={sign_info['team_identifier'] or 'not set'})")
    print(f"     ZIP:      {zip_path} ({zip_size:,} bytes)")
    print(f"     Manifest: {manifest_path}")
    print(f"     Sig:      {manifest_sig_path}")
    print(f"     Appcast:  {appcast_path}")
    print(f"     Sums:     {sums_path}")
    return manifest


def verify_release_artifacts(
    *,
    out_dir: Path,
    public_key_base64: str | None = None,
    skip_codesign: bool = False,
    current_team_identifier: str | None = None,
) -> dict[str, Any]:
    out_dir = out_dir.resolve()
    updates_dir = out_dir / "updates"
    manifest_path = updates_dir / "latest-mac.json"
    sig_path = updates_dir / "latest-mac.json.sig"
    appcast_path = updates_dir / "appcast.xml"
    sums_path = updates_dir / "SHA256SUMS.txt"

    for req in (manifest_path, sig_path, appcast_path, sums_path):
        if not req.is_file():
            raise FileNotFoundError(f"Missing required release artifact: {req}")

    pub_b64 = (public_key_base64 or read_embedded_public_key_base64()).strip()
    pub_raw = base64.b64decode(pub_b64)
    if len(pub_raw) != 32 or all(b == 0 for b in pub_raw):
        raise ValueError("Invalid Ed25519 public key (must be non-zero 32-byte Base64).")

    # 1. Verify latest-mac.json.sig BEFORE trusting manifest JSON
    manifest_bytes = manifest_path.read_bytes()
    sig_bytes = base64.b64decode(sig_path.read_text(encoding="utf-8").strip())
    if not verify_ed25519(pub_raw, manifest_bytes, sig_bytes):
        raise ValueError("Manifest Ed25519 signature verification FAILED!")

    manifest = json.loads(manifest_bytes.decode("utf-8"))
    if manifest.get("schema_version") != 1:
        raise ValueError(f"Unsupported schema_version: {manifest.get('schema_version')!r}")

    asset = manifest["asset"]
    zip_path = out_dir / Path(asset["filename"]).name
    if not zip_path.is_file():
        raise FileNotFoundError(f"Archive referenced by manifest not found: {zip_path}")

    # 2. Verify archive exact size, SHA-256, and Ed25519 archive signature
    actual_size = zip_path.stat().st_size
    if actual_size != int(asset["size_bytes"]):
        raise ValueError(f"Archive size mismatch: expected {asset['size_bytes']}, got {actual_size}")

    actual_sha_bytes = sha256_file(zip_path)
    actual_sha_hex = actual_sha_bytes.hex()
    if actual_sha_hex.lower() != str(asset["sha256"]).lower():
        raise ValueError(f"Archive SHA-256 mismatch: expected {asset['sha256']}, got {actual_sha_hex}")

    asset_sig_bytes = base64.b64decode(asset["ed25519_sig"])
    if not verify_ed25519(pub_raw, actual_sha_bytes, asset_sig_bytes):
        raise ValueError("Archive Ed25519 signature verification FAILED!")

    # 3. Validate ZIP entry paths AND symlinks BEFORE extraction (prevent symlink-escape write outside temp dir)
    with zipfile.ZipFile(zip_path, "r") as zf:
        for info in zf.infolist():
            name = info.filename
            if name.startswith(("/", "\\")) or "\x00" in name or ".." in Path(name).parts:
                raise ValueError(f"Unsafe archive entry path detected: {name!r}")
            if stat.S_ISLNK(info.external_attr >> 16):
                link_target = zf.read(info).decode("utf-8", errors="replace")
                if os.path.isabs(link_target) or link_target.startswith("\\"):
                    raise ValueError(f"Absolute symlink rejected in archive: {name} -> {link_target}")
                virtual_root = Path("/__ota_root__")
                resolved_virtual = Path(os.path.normpath(str((virtual_root / Path(name).parent / link_target))))
                if resolved_virtual != virtual_root and virtual_root not in resolved_virtual.parents:
                    raise ValueError(f"Escaping symlink rejected in archive: {name} -> {link_target}")

    with tempfile.TemporaryDirectory(prefix="echobean-ota-verify-") as td:
        os.chmod(td, 0o700)
        extract_dir = Path(td).resolve()
        if platform.system() == "Darwin" and Path("/usr/bin/ditto").is_file():
            subprocess.run(["/usr/bin/ditto", "-x", "-k", str(zip_path), str(extract_dir)], check=True)
        else:
            with zipfile.ZipFile(zip_path, "r") as zf:
                for info in zf.infolist():
                    dest = extract_dir / info.filename
                    if stat.S_ISLNK(info.external_attr >> 16):
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        link_target = zf.read(info).decode("utf-8")
                        os.symlink(link_target, dest)
                    else:
                        zf.extract(info, extract_dir)

        # Verify no absolute or escaping symlinks exist inside the extracted archive
        root_str = str(extract_dir)
        root_prefix = root_str if root_str.endswith("/") else root_str + "/"
        for dirpath, dirnames, filenames in os.walk(extract_dir, followlinks=False):
            for entry_name in list(dirnames) + list(filenames):
                entry_path = Path(dirpath) / entry_name
                if entry_path.is_symlink():
                    link_target = os.readlink(entry_path)
                    if os.path.isabs(link_target):
                        raise ValueError(f"Absolute symlink rejected in archive: {entry_path.name} -> {link_target}")
                    resolved = (entry_path.parent / link_target).resolve()
                    resolved_str = str(resolved)
                    if resolved_str != root_str and not resolved_str.startswith(root_prefix):
                        raise ValueError(f"Escaping symlink rejected in archive: {entry_path.name} -> {link_target}")

        apps = [p for p in extract_dir.iterdir() if p.name not in ("__MACOSX", ".DS_Store") and p.suffix == ".app"]
        if len(apps) != 1:
            raise ValueError(f"Expected strictly 1 .app bundle in archive, found {len(apps)}")
        app_url = apps[0]
        plist = plistlib.loads((app_url / "Contents" / "Info.plist").read_bytes())
        if plist.get("CFBundleIdentifier") != EXPECTED_BUNDLE_ID:
            raise ValueError(f"CFBundleIdentifier mismatch: {plist.get('CFBundleIdentifier')!r}")
        if plist.get("CFBundleShortVersionString") != manifest["version"]:
            raise ValueError(
                f"CFBundleShortVersionString mismatch: expected {manifest['version']!r}, got {plist.get('CFBundleShortVersionString')!r}"
            )
        if str(plist.get("CFBundleVersion")) != str(manifest["build"]):
            raise ValueError(
                f"CFBundleVersion mismatch: expected {manifest['build']!r}, got {plist.get('CFBundleVersion')!r}"
            )
        if platform.system() == "Darwin" and not skip_codesign:
            subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app_url)], check=True)
            bundle_sign_info = inspect_app_codesign(app_url)
            validate_team_id_transition(current_team_identifier, bundle_sign_info["team_identifier"])

    # 4. Validate appcast.xml & SHA256SUMS.txt
    xml_root = ET.fromstring(appcast_path.read_text(encoding="utf-8"))
    ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
    sv_el = xml_root.find(".//item/sparkle:shortVersionString", ns)
    if sv_el is None or (sv_el.text or "").strip() != manifest["version"]:
        raise ValueError("appcast.xml shortVersionString does not match manifest version.")

    for line in sums_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        expected_hex, filename = line.split(None, 1)
        filename = filename.strip()
        candidate = (updates_dir / filename) if (updates_dir / filename).is_file() else (out_dir / filename)
        if not candidate.is_file():
            raise FileNotFoundError(f"SHA256SUMS.txt references missing file: {filename}")
        got_hex = sha256_file(candidate).hex()
        if got_hex.lower() != expected_hex.lower():
            raise ValueError(f"SHA256SUMS mismatch for {filename}: expected {expected_hex}, got {got_hex}")

    print(
        f"[VERIFIED] Echooooo macOS OTA v{manifest['version']} (build {manifest['build']}) — "
        "manifest Ed25519, archive SHA-256 + Ed25519, Info.plist, codesign, appcast.xml, SHA256SUMS all PASS."
    )
    return manifest


def publish_github_release(
    *,
    out_dir: Path,
    tag_override: str | None = None,
    draft: bool = False,
    dry_run: bool = False,
    public_key_base64: str | None = None,
    skip_codesign: bool = False,
) -> dict[str, Any]:
    manifest = verify_release_artifacts(
        out_dir=out_dir,
        public_key_base64=public_key_base64,
        skip_codesign=skip_codesign,
    )
    out_dir = out_dir.resolve()
    updates_dir = out_dir / "updates"
    version = manifest["version"]
    tag = tag_override or f"v{version}"
    title = manifest["release_title"]

    assets: list[Path] = [
        out_dir / manifest["asset"]["filename"],
        updates_dir / "latest-mac.json",
        updates_dir / "latest-mac.json.sig",
        updates_dir / "appcast.xml",
        updates_dir / "SHA256SUMS.txt",
    ]
    dmg_path = out_dir / "Echooooo-macOS-arm64.dmg"
    if dmg_path.is_file():
        assets.insert(1, dmg_path)

    create_cmd = ["gh", "release", "create", tag, "--title", f"{title} ({tag})", "--notes", manifest["notes_markdown"]]
    if draft:
        create_cmd.append("--draft")
    if manifest.get("channel") == "beta":
        create_cmd.append("--prerelease")
    create_cmd.extend(str(p) for p in assets)

    upload_cmd = ["gh", "release", "upload", tag, *(str(p) for p in assets), "--clobber"]

    plan = {
        "tag": tag,
        "draft": draft,
        "dry_run": dry_run,
        "assets": [
            {"name": p.name, "path": str(p), "size_bytes": p.stat().st_size, "sha256": sha256_file(p).hex()}
            for p in assets
        ],
        "create_command": create_cmd,
        "upload_command": upload_cmd,
    }

    if dry_run:
        print(f"[DRY-RUN] GitHub Release plan for {tag} ({len(assets)} verified assets):")
        for item in plan["assets"]:
            print(f"  - {item['name']} ({item['size_bytes']:,} bytes) sha256={item['sha256'][:16]}...")
        print(f"[DRY-RUN] Create cmd: {' '.join(create_cmd[:6])} ... <{len(assets)} files>")
        print("[DRY-RUN] No network mutation performed.")
        return plan

    view_proc = subprocess.run(["gh", "release", "view", tag], capture_output=True)
    if view_proc.returncode == 0:
        subprocess.run(upload_cmd, check=True)
    else:
        subprocess.run(create_cmd, check=True)
    print(f"[PUBLISHED] GitHub Release {tag} updated with {len(assets)} verified assets.")
    return plan


class _QuietOTAHandler(http.server.SimpleHTTPRequestHandler):
    def end_headers(self) -> None:
        if self.path.split("?", 1)[0].endswith("latest-mac.json"):
            local_path = Path(self.translate_path(self.path))
            sig_path = local_path.with_name(local_path.name + ".sig")
            if sig_path.is_file():
                self.send_header("X-Echo-Signature", sig_path.read_text(encoding="utf-8").strip())
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return


def serve_local_feed(directory: Path, host: str = "127.0.0.1", port: int = 0) -> int:
    serve_dir = directory.resolve()
    if not serve_dir.is_dir():
        raise FileNotFoundError(f"Directory does not exist: {serve_dir}")

    handler_cls = functools.partial(_QuietOTAHandler, directory=str(serve_dir))
    socketserver.TCPServer.allow_reuse_address = True
    httpd = socketserver.TCPServer((host, port), handler_cls)
    bound_port = httpd.server_address[1]

    def _shutdown_handler(_signum: int, _frame: Any) -> None:
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, _shutdown_handler)
    signal.signal(signal.SIGINT, _shutdown_handler)

    ready_payload = {
        "ready": True,
        "host": host,
        "port": bound_port,
        "feed_url": f"http://{host}:{bound_port}/updates/latest-mac.json"
        if (serve_dir / "updates" / "latest-mac.json").is_file()
        else f"http://{host}:{bound_port}/latest-mac.json",
    }
    print(json.dumps(ready_payload), flush=True)

    try:
        httpd.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
    return 0


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Echooooo macOS OTA Publisher & Verifier")
    parser.add_argument("--init-keys", action="store_true", help="Generate Ed25519 keypair outside repo and embed public key.")
    parser.add_argument("--force", action="store_true", help="Overwrite existing private key when used with --init-keys.")
    parser.add_argument("--key-path", type=Path, default=None, help="Override private key path (default ~/.config/echobean/release_ed25519.key).")

    parser.add_argument("--build", action="store_true", help="Build/package ZIP, signed latest-mac.json, .sig, appcast.xml, and SHA256SUMS.txt.")
    parser.add_argument("--verify", action="store_true", help="Verify cryptographic signatures, archive SHA-256, Info.plist, codesign, and appcast.xml.")
    parser.add_argument("--publish-github", action="store_true", help="Publish verified OTA assets via gh CLI.")
    parser.add_argument("--serve-local", action="store_true", help="Serve local OTA directory over HTTP for E2E testing.")

    parser.add_argument("--out-dir", type=Path, default=REPO_ROOT / "dist", help="Output directory (default: dist).")
    parser.add_argument("--app-bundle", type=Path, default=None, help="Explicit path to Echooooo.app bundle.")
    parser.add_argument("--skip-app-build", action="store_true", help="Reuse existing Echooooo.app without invoking build scripts.")
    parser.add_argument("--skip-dmg", action="store_true", help="Skip DMG packaging (build .app and OTA .zip only).")
    parser.add_argument("--skip-codesign", action="store_true", help="Skip codesign verification (unit test / non-macOS use only).")

    parser.add_argument("--version", default=None, help="Override semantic version (default: root VERSION).")
    parser.add_argument("--build-number", type=int, default=None, help="Override integer build number.")
    parser.add_argument("--channel", choices=("stable", "beta"), default="stable", help="Release channel.")
    parser.add_argument("--min-macos", default="14.0", help="Minimum macOS version.")
    parser.add_argument("--critical", action="store_true", help="Mark release as critical.")
    parser.add_argument("--notes-file", type=Path, default=None, help="Markdown file with Chinese highlights.")
    parser.add_argument("--release-title", default=None, help="Clean Chinese release headline.")
    parser.add_argument("--highlight", action="append", default=None, help="Repeatable concise Chinese highlight.")
    parser.add_argument("--mirror-base-url", action="append", default=None, help="Optional extra mirror base URL(s) for asset failover.")
    parser.add_argument("--asset-url", action="append", default=None, help="Explicit archive URL(s) override (for E2E/custom hosting).")
    parser.add_argument(
        "--sign-identity",
        default=os.environ.get("ECHOBEAN_CODESIGN_IDENTITY") or os.environ.get("MACOS_SIGN_IDENTITY", ""),
        help="Optional signing identity (env: ECHOBEAN_CODESIGN_IDENTITY / MACOS_SIGN_IDENTITY; default: auto-discover keychain cert).",
    )
    parser.add_argument("--adhoc", action="store_true", help="Force ad-hoc signing ($0 local/CI build, overrides signing env vars).")
    parser.add_argument("--notary-profile", default=os.environ.get("MACOS_NOTARY_PROFILE", ""), help="Optional notarytool keychain profile.")
    parser.add_argument("--public-key-base64", default=None, help="Optional Ed25519 public key Base64 override for --verify.")

    parser.add_argument("--tag", default=None, help="GitHub release tag override (default v<VERSION>).")
    parser.add_argument("--draft", action="store_true", help="Create GitHub release as draft.")
    parser.add_argument("--dry-run", action="store_true", help="Print GitHub release plan without mutating GitHub.")

    parser.add_argument("--dir", type=Path, default=None, help="Directory to serve for --serve-local.")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host for --serve-local.")
    parser.add_argument("--port", type=int, default=0, help="Bind port for --serve-local (0 = ephemeral).")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if not any([args.init_keys, args.build, args.verify, args.publish_github, args.serve_local]):
        parser.print_help()
        return 1

    if args.init_keys:
        rc = cmd_init_keys(key_path=args.key_path or DEFAULT_KEY_PATH, force=args.force)
        if rc != 0:
            return rc

    if args.build:
        build_release_artifacts(
            out_dir=args.out_dir,
            app_bundle=args.app_bundle,
            version_override=args.version,
            build_override=args.build_number,
            channel=args.channel,
            min_macos=args.min_macos,
            critical=args.critical,
            notes_file=args.notes_file,
            release_title=args.release_title,
            highlights=args.highlight,
            mirror_base_urls=args.mirror_base_url,
            asset_urls_override=args.asset_url,
            skip_app_build=args.skip_app_build,
            skip_dmg=args.skip_dmg,
            sign_identity=None if args.adhoc else (args.sign_identity or None),
            adhoc=args.adhoc,
            notary_profile=args.notary_profile or None,
            key_path=args.key_path,
        )

    if args.verify and not args.publish_github:
        verify_release_artifacts(
            out_dir=args.out_dir,
            public_key_base64=args.public_key_base64,
            skip_codesign=args.skip_codesign,
        )

    if args.publish_github:
        publish_github_release(
            out_dir=args.out_dir,
            tag_override=args.tag,
            draft=args.draft,
            dry_run=args.dry_run,
            public_key_base64=args.public_key_base64,
            skip_codesign=args.skip_codesign,
        )

    if args.serve_local:
        target_dir = args.dir or args.out_dir
        return serve_local_feed(directory=target_dir, host=args.host, port=args.port)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
