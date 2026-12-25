"""Unit & integration tests for scripts/release_mac_update.py (macOS OTA Publisher)."""

from __future__ import annotations

import base64
import json
import os
import plistlib
import stat
import subprocess
import sys
import urllib.request
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts"))

import release_mac_update as ota  # noqa: E402


def _make_stub_app(root: Path, version: str = "1.6.1", build: int = 161, bundle_id: str = "com.echobean.mac") -> Path:
    app_dir = root / "Echooooo.app"
    macos_dir = app_dir / "Contents" / "MacOS"
    macos_dir.mkdir(parents=True, exist_ok=True)
    exe = macos_dir / "EchoBeanMac"
    exe.write_text("#!/bin/sh\necho Echooooo\n", encoding="utf-8")
    os.chmod(exe, 0o755)
    plist = {
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleDisplayName": "Echooooo",
        "CFBundleExecutable": "EchoBeanMac",
        "CFBundleIdentifier": bundle_id,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "Echooooo",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": str(build),
    }
    (app_dir / "Contents" / "Info.plist").write_bytes(plistlib.dumps(plist))
    return app_dir


def test_ed25519_keygen_init_permissions_and_no_private_key_stdout(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    key_path = tmp_path / "secure" / "release_ed25519.key"
    fake_anchor = tmp_path / "UpdateTrustAnchor.swift"
    fake_anchor.write_text(
        '// ECHO_UPDATE_PUBLIC_KEY_BEGIN\n'
        '    public static let pinnedPublicKeyBase64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="\n'
        '    // ECHO_UPDATE_PUBLIC_KEY_END\n',
        encoding="utf-8",
    )

    rc = ota.cmd_init_keys(key_path=key_path, force=False, anchor_path=fake_anchor)
    assert rc == 0
    assert key_path.is_file()
    mode = stat.S_IMODE(key_path.stat().st_mode)
    assert mode == 0o600

    captured = capsys.readouterr()
    assert "BEGIN PRIVATE KEY" not in captured.out
    assert "BEGIN PRIVATE KEY" not in captured.err

    embedded_b64 = ota.read_embedded_public_key_base64(anchor_path=fake_anchor)
    pub_raw = base64.b64decode(embedded_b64)
    assert len(pub_raw) == 32
    assert any(b != 0 for b in pub_raw)

    # Round-trip sign & verify + tamper reject
    priv_pem = ota.load_private_key_pem(key_path)
    msg = b'{"version":"1.6.1"}'
    sig = ota.sign_ed25519(priv_pem, msg)
    assert ota.verify_ed25519(pub_raw, msg, sig)
    assert not ota.verify_ed25519(pub_raw, msg + b"x", sig)


def test_private_key_input_formats() -> None:
    priv_pem, pub_raw = ota.generate_ed25519_keypair()

    # 1. Raw PEM
    p1 = ota.parse_private_key_input(priv_pem.decode("utf-8"))
    assert ota.derive_public_key_raw(p1) == pub_raw

    # 2. Escaped-newline PEM (GitHub Actions secret copy-paste)
    escaped = priv_pem.decode("utf-8").replace("\n", "\\n")
    p2 = ota.parse_private_key_input(escaped)
    assert ota.derive_public_key_raw(p2) == pub_raw

    # 3. Base64-encoded PEM
    b64_pem = base64.b64encode(priv_pem).decode("ascii")
    p3 = ota.parse_private_key_input(b64_pem)
    assert ota.derive_public_key_raw(p3) == pub_raw


def test_openssl3_fallback_roundtrip(monkeypatch: pytest.MonkeyPatch) -> None:
    if ota._find_openssl3() is None:
        pytest.skip("OpenSSL 3 not available on host")
    monkeypatch.setattr(ota, "_has_cryptography_ed25519", lambda: False)
    priv_pem, pub_raw = ota.generate_ed25519_keypair()
    assert len(pub_raw) == 32
    assert ota.derive_public_key_raw(priv_pem) == pub_raw
    msg = b"echooooo-openssl3-fallback-test"
    sig = ota.sign_ed25519(priv_pem, msg)
    assert len(sig) == 64
    assert ota.verify_ed25519(pub_raw, msg, sig)
    assert not ota.verify_ed25519(pub_raw, msg + b"!", sig)


def test_build_verify_tamper_detection_and_github_dry_run(tmp_path: Path) -> None:
    key_path = tmp_path / "release_ed25519.key"
    priv_pem, pub_raw = ota.generate_ed25519_keypair()
    key_path.write_bytes(priv_pem)
    os.chmod(key_path, 0o600)
    pub_b64 = base64.b64encode(pub_raw).decode("ascii")

    app_bundle = _make_stub_app(tmp_path / "src", version="1.6.1", build=161)
    out_dir = tmp_path / "dist"
    # Create a fake DMG alongside so SHA256SUMS & dry-run plan include both .zip and .dmg
    out_dir.mkdir(parents=True)
    (out_dir / "Echooooo-macOS-arm64.dmg").write_bytes(b"fake-dmg-content")

    manifest = ota.build_release_artifacts(
        out_dir=out_dir,
        app_bundle=app_bundle,
        version_override="1.6.1",
        build_override=161,
        channel="stable",
        release_title="Echooooo v1.6.1 测试版",
        highlights=["新增应用内推送更新", "支持中国区多镜像加速"],
        mirror_base_urls=["https://cdn.example.com/echooooo/v1.6.1"],
        skip_app_build=True,
        skip_dmg=True,
        key_path=key_path,
        repo_slug="zujianzhao4-coder/Echooooo",
    )

    assert manifest["schema_version"] == 1
    assert manifest["version"] == "1.6.1"
    assert manifest["build"] == 161
    assert len(manifest["asset"]["urls"]) == 2
    assert manifest["asset"]["urls"][0].startswith("https://github.com/zujianzhao4-coder/Echooooo/releases/download/v1.6.1/")
    assert manifest["asset"]["urls"][1] == "https://cdn.example.com/echooooo/v1.6.1/Echooooo-macOS-arm64.zip"

    # Full verify passes
    verified = ota.verify_release_artifacts(out_dir=out_dir, public_key_base64=pub_b64, skip_codesign=True)
    assert verified["version"] == "1.6.1"

    # Dry-run GitHub release plan validates all 6 expected assets without mutating GitHub
    plan = ota.publish_github_release(
        out_dir=out_dir,
        draft=True,
        dry_run=True,
        public_key_base64=pub_b64,
        skip_codesign=True,
    )
    asset_names = [a["name"] for a in plan["assets"]]
    assert asset_names == [
        "Echooooo-macOS-arm64.zip",
        "Echooooo-macOS-arm64.dmg",
        "latest-mac.json",
        "latest-mac.json.sig",
        "appcast.xml",
        "SHA256SUMS.txt",
    ]
    assert plan["dry_run"] is True
    assert "--draft" in plan["create_command"]

    # Wrong public key MUST fail verify
    _, wrong_pub = ota.generate_ed25519_keypair()
    with pytest.raises(ValueError, match="Manifest Ed25519 signature"):
        ota.verify_release_artifacts(
            out_dir=out_dir,
            public_key_base64=base64.b64encode(wrong_pub).decode("ascii"),
            skip_codesign=True,
        )

    # 1-byte tampered manifest MUST fail verify
    manifest_file = out_dir / "updates" / "latest-mac.json"
    orig_manifest = manifest_file.read_bytes()
    manifest_file.write_bytes(orig_manifest.replace(b"1.6.1", b"1.6.9", 1))
    with pytest.raises(ValueError, match="Manifest Ed25519 signature"):
        ota.verify_release_artifacts(out_dir=out_dir, public_key_base64=pub_b64, skip_codesign=True)
    manifest_file.write_bytes(orig_manifest)

    # 1-byte tampered zip MUST fail verify
    zip_file = out_dir / "Echooooo-macOS-arm64.zip"
    orig_zip = zip_file.read_bytes()
    tampered_zip = bytearray(orig_zip)
    tampered_zip[-1] ^= 0x01
    zip_file.write_bytes(bytes(tampered_zip))
    with pytest.raises(ValueError, match="SHA-256 mismatch"):
        ota.verify_release_artifacts(out_dir=out_dir, public_key_base64=pub_b64, skip_codesign=True)


def test_serve_local_serves_manifest_sig_header_and_stops_cleanly(tmp_path: Path) -> None:
    key_path = tmp_path / "release_ed25519.key"
    priv_pem, _ = ota.generate_ed25519_keypair()
    key_path.write_bytes(priv_pem)
    os.chmod(key_path, 0o600)

    app_bundle = _make_stub_app(tmp_path / "src", version="1.6.1", build=161)
    out_dir = tmp_path / "dist"
    ota.build_release_artifacts(
        out_dir=out_dir,
        app_bundle=app_bundle,
        version_override="1.6.1",
        build_override=161,
        skip_app_build=True,
        skip_dmg=True,
        key_path=key_path,
    )

    proc = subprocess.Popen(
        [sys.executable, str(REPO_ROOT / "scripts" / "release_mac_update.py"), "--serve-local", "--dir", str(out_dir), "--port", "0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        assert proc.stdout is not None
        ready_line = proc.stdout.readline().strip()
        ready = json.loads(ready_line)
        assert ready["ready"] is True
        feed_url = ready["feed_url"]

        with urllib.request.urlopen(feed_url, timeout=5) as resp:
            assert resp.status == 200
            sig_header = resp.headers.get("X-Echo-Signature")
            assert sig_header and len(base64.b64decode(sig_header)) == 64
            payload = json.loads(resp.read().decode("utf-8"))
            assert payload["version"] == "1.6.1"

        with urllib.request.urlopen(feed_url + ".sig", timeout=5) as sig_resp:
            assert sig_resp.status == 200
            assert sig_resp.read().decode("utf-8").strip() == sig_header
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def test_insecure_http_mirror_rejected(tmp_path: Path) -> None:
    key_path = tmp_path / "release_ed25519.key"
    priv_pem, _ = ota.generate_ed25519_keypair()
    key_path.write_bytes(priv_pem)
    os.chmod(key_path, 0o600)

    app_bundle = _make_stub_app(tmp_path / "src", version="1.6.1", build=161)
    with pytest.raises(ValueError, match="https://"):
        ota.build_release_artifacts(
            out_dir=tmp_path / "dist",
            app_bundle=app_bundle,
            version_override="1.6.1",
            build_override=161,
            mirror_base_urls=["http://insecure-mirror.example.com/ota"],
            skip_app_build=True,
            skip_dmg=True,
            key_path=key_path,
        )


def test_verify_allows_internal_symlinks_and_rejects_escaping_or_absolute_symlinks(tmp_path: Path) -> None:
    key_path = tmp_path / "release_ed25519.key"
    priv_pem, pub_raw = ota.generate_ed25519_keypair()
    key_path.write_bytes(priv_pem)
    os.chmod(key_path, 0o600)
    pub_b64 = base64.b64encode(pub_raw).decode("ascii")

    # 1. Valid internal relative symlink (like PyInstaller PIL/.dylibs) passes verification
    ok_app = _make_stub_app(tmp_path / "ok_src", version="1.6.1", build=161)
    res_dir = ok_app / "Contents" / "Resources" / "backend-runtime" / "_internal"
    pil_dir = res_dir / "PIL" / ".dylibs"
    pil_dir.mkdir(parents=True)
    (pil_dir / "libpng.dylib").write_bytes(b"dylib")
    os.symlink("PIL/.dylibs/libpng.dylib", res_dir / "libpng.dylib")

    ok_out = tmp_path / "ok_dist"
    ota.build_release_artifacts(
        out_dir=ok_out,
        app_bundle=ok_app,
        version_override="1.6.1",
        build_override=161,
        skip_app_build=True,
        skip_dmg=True,
        key_path=key_path,
    )
    verified = ota.verify_release_artifacts(out_dir=ok_out, public_key_base64=pub_b64, skip_codesign=True)
    assert verified["version"] == "1.6.1"

    # 2. Escaping relative symlink is rejected by verify_release_artifacts
    evil_app = _make_stub_app(tmp_path / "evil_src", version="1.6.1", build=161)
    evil_res = evil_app / "Contents" / "Resources"
    evil_res.mkdir(parents=True, exist_ok=True)
    os.symlink("../../../../../../tmp/evil", evil_res / "escape-link")

    evil_out = tmp_path / "evil_dist"
    ota.build_release_artifacts(
        out_dir=evil_out,
        app_bundle=evil_app,
        version_override="1.6.1",
        build_override=161,
        skip_app_build=True,
        skip_dmg=True,
        key_path=key_path,
    )
    with pytest.raises(ValueError, match="Escaping symlink"):
        ota.verify_release_artifacts(out_dir=evil_out, public_key_base64=pub_b64, skip_codesign=True)

    # 3. Absolute symlink is rejected by verify_release_artifacts
    abs_app = _make_stub_app(tmp_path / "abs_src", version="1.6.1", build=161)
    abs_res = abs_app / "Contents" / "Resources"
    abs_res.mkdir(parents=True, exist_ok=True)
    os.symlink("/etc/hosts", abs_res / "abs-link")

    abs_out = tmp_path / "abs_dist"
    ota.build_release_artifacts(
        out_dir=abs_out,
        app_bundle=abs_app,
        version_override="1.6.1",
        build_override=161,
        skip_app_build=True,
        skip_dmg=True,
        key_path=key_path,
    )
    with pytest.raises(ValueError, match="Absolute symlink"):
        ota.verify_release_artifacts(out_dir=abs_out, public_key_base64=pub_b64, skip_codesign=True)


def test_parse_codesign_details_and_team_id_transitions() -> None:
    adhoc = ota.parse_codesign_details(
        "Executable=/tmp/Echooooo.app/Contents/MacOS/EchoBeanMac\n"
        "Signature=adhoc\n"
        "TeamIdentifier=not set\n"
    )
    assert adhoc == {"mode": "adhoc", "team_identifier": None, "authority": None}

    apple_dev = ota.parse_codesign_details(
        "Executable=/tmp/Echooooo.app/Contents/MacOS/EchoBeanMac\n"
        "Authority=Apple Development: Example Dev (ABCDE12345)\n"
        "Authority=Apple Worldwide Developer Relations Certification Authority\n"
        "TeamIdentifier=TEAM123456\n"
    )
    assert apple_dev == {
        "mode": "apple-development",
        "team_identifier": "TEAM123456",
        "authority": "Apple Development: Example Dev (ABCDE12345)",
    }

    dev_id = ota.parse_codesign_details(
        "Authority=Developer ID Application: Example Corp (TEAM999999)\n"
        "TeamIdentifier=TEAM999999\n"
    )
    assert dev_id["mode"] == "developer-id"
    assert dev_id["team_identifier"] == "TEAM999999"

    # adhoc -> TeamID succeeds
    ota.validate_team_id_transition(None, "TEAM123456")
    ota.validate_team_id_transition("not set", "TEAM123456")
    # TeamID -> same TeamID succeeds
    ota.validate_team_id_transition("TEAM123456", "TEAM123456")
    # TeamID -> different TeamID fails
    with pytest.raises(ValueError, match="TeamIdentifier mismatch"):
        ota.validate_team_id_transition("TEAM123456", "OTHER99999")
    # TeamID -> adhoc fails
    with pytest.raises(ValueError, match="TeamIdentifier mismatch"):
        ota.validate_team_id_transition("TEAM123456", None)


def test_build_release_forwards_signing_mode_and_logs_team_id(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    key_path = tmp_path / "release_ed25519.key"
    priv_pem, _ = ota.generate_ed25519_keypair()
    key_path.write_bytes(priv_pem)
    os.chmod(key_path, 0o600)

    recorded_cmds: list[list[str]] = []
    real_run = ota.subprocess.run

    def fake_run(cmd: list[str], cwd: Path | None = None, check: bool = False, **kwargs: object) -> subprocess.CompletedProcess[str]:
        if cmd and cmd[0] == "bash":
            recorded_cmds.append(list(cmd))
            target_app = Path(cmd[-1])
            if target_app.suffix == ".app":
                _make_stub_app(target_app.parent, version="1.6.1", build=161)
            return subprocess.CompletedProcess(cmd, 0)
        return real_run(cmd, cwd=cwd, check=check, **kwargs)  # type: ignore[arg-type]

    monkeypatch.setattr(ota.subprocess, "run", fake_run)
    monkeypatch.setattr(
        ota,
        "inspect_app_codesign",
        lambda _p: {"mode": "apple-development", "team_identifier": "TEAM123456", "authority": "Apple Development: Test"},
    )

    out_dir = tmp_path / "dist_auto"
    ota.build_release_artifacts(
        out_dir=out_dir,
        version_override="1.6.1",
        build_override=161,
        skip_app_build=False,
        skip_dmg=True,
        key_path=key_path,
    )
    assert "--adhoc" not in recorded_cmds[-1]
    assert "--sign-identity" not in recorded_cmds[-1]
    stdout = capsys.readouterr().out
    assert "mode=apple-development" in stdout
    assert "TeamIdentifier=TEAM123456" in stdout

    # Explicit --adhoc via CLI overrides MACOS_SIGN_IDENTITY env var
    monkeypatch.setenv("MACOS_SIGN_IDENTITY", "Developer ID Application: Should Be Ignored")
    out_dir_adhoc = tmp_path / "dist_adhoc"
    rc = ota.main([
        "--build",
        "--adhoc",
        "--skip-dmg",
        "--out-dir", str(out_dir_adhoc),
        "--version", "1.6.1",
        "--build-number", "161",
        "--key-path", str(key_path),
    ])
    assert rc == 0
    assert "--adhoc" in recorded_cmds[-1]
    assert "--sign-identity" not in recorded_cmds[-1]

    # Explicit --sign-identity passthrough
    out_dir_id = tmp_path / "dist_id"
    ota.build_release_artifacts(
        out_dir=out_dir_id,
        version_override="1.6.1",
        build_override=161,
        skip_app_build=False,
        skip_dmg=True,
        sign_identity="Developer ID Application: Example Corp",
        key_path=key_path,
    )
    assert "--sign-identity" in recorded_cmds[-1]
    assert "Developer ID Application: Example Corp" in recorded_cmds[-1]
    assert "--adhoc" not in recorded_cmds[-1]

    # ECHOBEAN_CODESIGN_IDENTITY takes precedence over MACOS_SIGN_IDENTITY in CLI parser
    monkeypatch.setenv("ECHOBEAN_CODESIGN_IDENTITY", "Apple Development: Primary Env")
    monkeypatch.setenv("MACOS_SIGN_IDENTITY", "Apple Development: Fallback Env")
    args = ota.build_arg_parser().parse_args([])
    assert args.sign_identity == "Apple Development: Primary Env"


def test_real_codesign_adhoc_to_team_id_and_same_team_id(tmp_path: Path) -> None:
    if sys.platform != "darwin":
        pytest.skip("macOS-only codesign integration test")
    ident_proc = subprocess.run(
        ["security", "find-identity", "-v", "-p", "codesigning"],
        capture_output=True,
        text=True,
    )
    if ident_proc.returncode != 0:
        pytest.skip("security find-identity unavailable")
    import re
    m = re.search(r'"(Apple Development:[^"]+)"', ident_proc.stdout)
    if not m:
        pytest.skip("No Apple Development certificate in local keychain")
    identity = m.group(1)

    app_bundle = _make_stub_app(tmp_path / "src", version="1.6.1", build=161)
    subprocess.run(
        ["/usr/bin/codesign", "--force", "--options", "runtime", "--sign", identity, str(app_bundle)],
        check=True,
    )
    info = ota.inspect_app_codesign(app_bundle)
    assert info["mode"] == "apple-development"
    assert info["team_identifier"] and len(info["team_identifier"]) == 10

    key_path = tmp_path / "release_ed25519.key"
    priv_pem, pub_raw = ota.generate_ed25519_keypair()
    key_path.write_bytes(priv_pem)
    os.chmod(key_path, 0o600)
    pub_b64 = base64.b64encode(pub_raw).decode("ascii")

    out_dir = tmp_path / "dist_real"
    ota.build_release_artifacts(
        out_dir=out_dir,
        app_bundle=app_bundle,
        version_override="1.6.1",
        build_override=161,
        skip_app_build=True,
        skip_dmg=True,
        key_path=key_path,
    )

    # 1. adhoc (current_team_identifier=None) -> signed TeamID PASS
    ota.verify_release_artifacts(
        out_dir=out_dir,
        public_key_base64=pub_b64,
        skip_codesign=False,
        current_team_identifier=None,
    )
    # 2. Same TeamID -> same TeamID PASS
    ota.verify_release_artifacts(
        out_dir=out_dir,
        public_key_base64=pub_b64,
        skip_codesign=False,
        current_team_identifier=info["team_identifier"],
    )
    # 3. Different TeamID -> FAIL
    with pytest.raises(ValueError, match="TeamIdentifier mismatch"):
        ota.verify_release_artifacts(
            out_dir=out_dir,
            public_key_base64=pub_b64,
            skip_codesign=False,
            current_team_identifier="OTHER00000",
        )
