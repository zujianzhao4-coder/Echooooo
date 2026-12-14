# Echooooo macOS 原生客户端

基于 **SwiftUI + AppKit + AVFoundation + CoreImage + Network** 构建的原生 macOS 14+ 桌面客户端与菜单栏应用（`Echooooo.app`）。

## 目录结构

- `EchoBeanMac/`：SwiftPM 工程（不依赖 Xcode.app，CommandLineTools 即可编译）
- `generate_icon.py`：生成高分辨率渐变压克力声波图标（`.iconset`）
- `build_runtime.sh`：在隔离临时虚拟环境中通过 PyInstaller 与 `imageio-ffmpeg` 构建自包含 `dist/backend-runtime/`（零 `/opt/homebrew` 依赖）
- `build_app.sh`：编译 release 二进制、生成 `AppIcon.icns`、可选嵌入 `backend-runtime`（`--standalone`）、组装 `dist/Echooooo.app` 并执行 ad-hoc 签名
- `build_dmg.sh`：串联 `build_runtime.sh` + `build_app.sh --standalone` 并通过 `hdiutil` 生成可分发安装包 `dist/Echooooo-macOS-arm64.dmg`

## 主要功能模块

- **记录**：原生麦克风实时录音并自动转为文字；支持每日时间步进切换、窗口拖拽导入音频（`.m4a`/`.mp3`/`.wav`/`.opus`/`.ogg`/`.aac`/`.flac`）、`⌘K` 搜索、`⌘V` 链接快捷收藏，以及「今日总结 / 单条详情」双视图与导出。
- **设备**：统一管理已连接的随身录音器、Plaud 录音卡与自动同步文件夹，支持三步向导快捷添加设备，并在底部折叠区提供开发者硬件接入信息。
- **同步**：统一管理 Obsidian、Google Drive 与自定义同步文件夹自动备份，支持近 7 天资料一键导出到 NotebookLM。
- **设置**：通用与本机麦克风选择、本机离线或云端增强转写、AI 总结服务商配置、本地存储隐私位置与可选 iPhone 扫码配对，全部更改自动保存生效。

## 编译与打包

```bash
# 开发版（复用仓库 .venv / conda）
bash mac-app/build_app.sh

# 独立运行时 + 完整 DMG 分发包
bash mac-app/build_dmg.sh
```

默认输出路径为仓库根目录 `dist/Echooooo.app` 与 `dist/Echooooo-macOS-arm64.dmg`，也可通过参数或环境变量自定义输出路径：

```bash
bash mac-app/build_app.sh /Applications/Echooooo.app
bash mac-app/build_app.sh --standalone /tmp/Echooooo.app
```

## 运行说明

- 优先检测应用内 `Contents/Resources/backend-runtime/echobean-backend`；若存在则直接以自包含模式运行（并内置 `bin/ffmpeg`）。
- 否则回退至探测 `http://127.0.0.1:8765/api/health` 或自动定位仓库根目录（优先级：`ECHOBEAN_REPO_DIR` → 用户自定义目录 → `Info.plist` `EchoBeanRepoPath` → 应用上层目录 → `~/Workspace/echo-bean`）并以 `.venv/bin/python` 或 `~/miniforge3/bin/python -m backend` 拉起托管后端。
- 退出应用时自动清理其托管启动的后端子进程。
