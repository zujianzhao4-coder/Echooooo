# Echooooo macOS 原生客户端

基于 **SwiftUI + AppKit + AVFoundation + CoreImage + Network** 构建的原生 macOS 14+ 桌面客户端与菜单栏应用（`Echooooo.app`）。

## 目录结构

- `EchoBeanMac/`：SwiftPM 工程，包含 `EchoBeanMac` 应用目标与 `EchoUpdater` 原生 Ed25519 OTA 更新库（不依赖 Xcode.app，CommandLineTools 即可编译测试）
- `generate_icon.py`：生成高分辨率渐变压克力声波图标（`.iconset` 与 `--ios-icon`）
- `build_runtime.sh`：在隔离临时虚拟环境中通过 PyInstaller 与 `imageio-ffmpeg` 构建自包含 `dist/backend-runtime/`（全量扫描 `.dylib`/`.so`，零 Homebrew 运行时依赖）
- `build_app.sh`：编译 release 二进制、生成 `AppIcon.icns`、内置快捷指令与可选 `backend-runtime`（`--standalone`）、组装 `Echooooo.app` 并执行签名
- `build_dmg.sh`：串联 `build_runtime.sh` + `build_app.sh --standalone` 并通过 `hdiutil` 生成可分发安装包 `dist/Echooooo-macOS-<arch>.dmg`

## 主要功能模块

- **记录**：原生麦克风录音、悬浮胶囊 HUD、连续录音按场次收纳与章节纪要、可选 LLM 原文润色与个人词库、窗口拖拽导入音频（`.m4a`/`.qta`/`.mp3`/`.wav`/`.opus`/`.ogg`/`.aac`/`.flac`）、`⌘K` 词库扩展检索、`⌘V` 链接剪藏、`⌘J` 跨天与 Obsidian 联合问答。
- **设备**：统一管理随身录音器（FoloToy AI Passport / DIY ESP32）、Apple 语音备忘录、Plaud 录音卡与自动监听目录，底部折叠区提供固件刷机与调试入口。
- **同步**：统一管理 Obsidian、飞书 / Lark、Google Drive、NotebookLM 与自定义同步目录。
- **设置**：通用与麦克风选择、离线/云端转写、本地 Ollama / 云端大模型、环境自检与一键部署、隐私目录、iPhone 扫码配对与内置软件更新检查。

### 录音未上传时如何找回

正常录音、首次试录和自动补传都等服务端确认音频已落盘后才清理本地副本。跨天补传按录音开始的日期归档，而不是按重试日期归档。断网、配对口令不匹配或服务暂时不可用时，录音保留在本机，可在「设置」的待补传提示中重试。若某个文件多次被服务端拒收，「设置」会显示需要手动处理的录音数；点「在访达中查看」即可找回原文件。拖入应用的外部音频不受清理逻辑影响。

## 编译与打包

```bash
# 安装唯一本地开发副本到 /Applications/Echooooo.app（推荐）
make install

# 仅编译开发版到 dist/Echooooo.app
bash mac-app/build_app.sh

# 运行 EchoUpdater 单元测试
swift test --package-path mac-app/EchoBeanMac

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
- 否则回退至探测 `http://127.0.0.1:8765/api/health` 或自动定位仓库根目录（优先级：`ECHOBEAN_REPO_DIR` → 用户自定义目录 → `Info.plist` `EchoBeanRepoPath` → 应用上层目录 → 当前目录 → `~/Workspace/echo-bean`）并按 `ECHOBEAN_PYTHON` → `.venv/bin/python` → `~/miniforge3/bin/python` → 系统 `python3` 顺序拉起托管后端。
- 退出应用时自动清理其托管启动的后端子进程。
