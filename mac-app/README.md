# EchoBean (录音豆) macOS 原生客户端

基于 **SwiftUI + AppKit + CoreImage + Network** 构建的原生 macOS 14+ 桌面控制台与菜单栏常驻应用（`录音豆.app`）。

## 目录结构

- `EchoBeanMac/`：SwiftPM 工程（不依赖 Xcode.app，CommandLineTools 即可编译）
- `generate_icon.py`：生成高分辨率渐变压克力声波豆角图标（`.iconset`）
- `build_runtime.sh`：在隔离临时虚拟环境中通过 PyInstaller 与 `imageio-ffmpeg` 构建自包含 `dist/backend-runtime/`（零 `/opt/homebrew` 依赖）
- `build_app.sh`：编译 release 二进制、生成 `AppIcon.icns`、可选嵌入 `backend-runtime`（`--standalone`）、组装 `dist/录音豆.app` 并执行 ad-hoc 签名
- `build_dmg.sh`：串联 `build_runtime.sh` + `build_app.sh --standalone` 并通过 `hdiutil` 生成可分发安装包 `dist/EchoBean-macOS-arm64.dmg`

## 主要功能模块

- **工作台**：首次启动本地免费语音模型引导下载卡片（SenseVoiceSmall ~228 MB）；多来源时间线（录音、视频剪藏、高光、FoloToy / ESP32 / Omi / Plaud / 监听文件夹 / 本地拖入 / Webhook）、支持全局拖拽音频文件转写与实时上传进度提示、后台任务自动轮询刷新、`Cmd+K` 快速搜索、`Cmd+N` 快速剪藏、`Cmd+R` 刷新，以及「今日工作复盘 / 单条精读」双画布。
- **硬件与第三方**：突出展示 **FoloToy AI Passport (ESP32-C3)** 卡片（无 PSRAM · ES8311 · 4:1 ADPCM 小帧实时推流 · CW2017 电量遥测 · 物理三键交互）；实时查看已接入设备在线状态与电量；提供 ESP32 / Omi 局域网与 WebSocket 地址、Plaud 双轨接入（免资质目录监听 + Partner SDK）、自动监听文件夹管理与即时扫描，以及 Webhook 推送地址与一键测试 curl 生成。
- **知识沉淀**：统一管理 Obsidian 本地库、Google Drive 双模云盘、NotebookLM 近 7 天学习包导出与自定义同步目录。
- **设置**：配置本机 / 云端 ASR 识别引擎、DeepSeek / OpenAI 兼容总结大模型、存储路径、可选 iOS 扫码配对与实时服务日志。

## 编译与打包

```bash
# 开发版（复用仓库 .venv / conda）
bash mac-app/build_app.sh

# 独立运行时 + 完整 DMG 分发包
bash mac-app/build_dmg.sh
```

默认输出路径为仓库根目录 `dist/录音豆.app` 与 `dist/EchoBean-macOS-arm64.dmg`，也可通过参数或环境变量自定义输出路径：

```bash
bash mac-app/build_app.sh /Applications/录音豆.app
bash mac-app/build_app.sh --standalone /tmp/录音豆.app
```

## 运行说明

- 优先检测应用内 `Contents/Resources/backend-runtime/echobean-backend`；若存在则直接以自包含模式运行（并内置 `bin/ffmpeg`）。
- 否则回退至探测 `http://127.0.0.1:8765/api/health` 或自动定位仓库根目录（优先级：`ECHOBEAN_REPO_DIR` → 用户自定义目录 → `Info.plist` `EchoBeanRepoPath` → 应用上层目录 → `~/Workspace/echo-bean`）并以 `.venv/bin/python` 或 `~/miniforge3/bin/python -m backend` 拉起托管后端。
- 退出应用时自动清理其托管启动的后端子进程。
