"""PlatformIO post-build hook to merge bootloader, partitions, boot_app0, and app at 0x0."""

Import("env")  # type: ignore[name-defined]  # noqa: F821

import os
import subprocess


def _resolve_esptool_cmd(scons_env):
    python_exe = scons_env.subst("$PYTHONEXE")
    platform = scons_env.PioPlatform()
    esptool_dir = platform.get_package_dir("tool-esptoolpy") or ""
    esptool_py = os.path.join(esptool_dir, "esptool.py")
    if os.path.isfile(esptool_py):
        return [python_exe, esptool_py]
    return [python_exe, "-m", "esptool"]


def merge_firmware_bin(source, target, env):  # noqa: ARG001
    board_config = env.BoardConfig()
    chip = str(board_config.get("build.mcu", "esp32")).lower()
    pio_env = env.subst("$PIOENV")
    build_dir = env.subst("$BUILD_DIR")
    app_bin = str(target[0])
    app_offset = str(env.subst(str(env.get("ESP32_APP_OFFSET", "0x10000"))))
    merged_name = f"Echooooo-DIY-{pio_env}-full.bin"
    merged_path = os.path.join(build_dir, merged_name)

    extra_items = [env.subst(str(x)) for x in env.Flatten(env.get("FLASH_EXTRA_IMAGES", []))]
    if len(extra_items) % 2 != 0:
        raise RuntimeError(f"Unexpected FLASH_EXTRA_IMAGES layout: {extra_items}")

    # Omitting --flash_mode/--flash_freq/--flash_size preserves the compiled bootloader header (keep)
    cmd = _resolve_esptool_cmd(env) + [
        "--chip",
        chip,
        "merge_bin",
        "-o",
        merged_path,
    ]
    cmd.extend(extra_items)
    cmd.extend([app_offset, app_bin])

    print(f"[merge_firmware] Merging {chip} image -> {merged_path}")
    subprocess.run(cmd, check=True)


env.AddPostAction("$BUILD_DIR/${PROGNAME}.bin", merge_firmware_bin)  # type: ignore[name-defined]  # noqa: F821
