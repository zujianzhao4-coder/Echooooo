# EchoBean (录音豆) macOS 原生客户端

基于 **SwiftUI + AppKit + CoreImage + Network** 构建的原生 macOS 14+ 桌面控制台与菜单栏常驻应用（`录音豆.app`）。

## 目录结构

- `EchoBeanMac/`：SwiftPM 工程（不依赖 Xcode.app，CommandLineTools 即可编译）
- `generate_icon.py`：生成高分辨率渐变压克力声波豆角图标（`.iconset`）
- `build_app.sh`：编译 release 二进制、生成 `AppIcon.icns`、组装 `dist/录音豆.app` 并执行 ad-hoc 签名

## 主要功能模块

- **工作台**：多来源时间线（录音、视频剪藏、高光、ESP32 / Omi / Plaud / 监听文件夹 / 本地拖入 / Webhook）、支持全局拖拽音频文件转写、`Cmd+K` 快速搜索、`Cmd+N` 快速剪藏、`Cmd+R` 刷新，以及「今日工作复盘 / 单条精读」双画布。
- **硬件与第三方**：实时查看已接入设备在线状态与电量；提供 ESP32 / Omi 局域网与 WebSocket 地址、Plaud 双轨接入（免资质目录监听 + Partner SDK）、自动监听文件夹管理与即时扫描，以及 Webhook 推送地址与一键测试 curl 生成。
- **知识沉淀**：统一管理 Obsidian 本地库、Google Drive 双模云盘、NotebookLM 近 7 天学习包导出与自定义同步目录。
- **设置**：配置本机 / 云端 ASR 识别引擎、DeepSeek / OpenAI 兼容总结大模型、存储路径、可选 iOS 扫码配对与实时服务日志。

## 编译与打包

```bash
bash mac-app/build_app.sh
```

默认输出路径为仓库根目录 `dist/录音豆.app`，也可通过参数或 `ECHOBEAN_APP_OUTPUT` 环境变量自定义输出路径：

```bash
bash mac-app/build_app.sh /Applications/录音豆.app
```

## 运行说明

- 启动时自动探测 `http://127.0.0.1:8765/api/health`；若尚未运行，则自动定位仓库根目录（优先级：`ECHOBEAN_REPO_DIR` → 用户自定义目录 → `Info.plist` `EchoBeanRepoPath` → 应用上层目录 → `~/Workspace/echo-bean`）并以 `.venv/bin/python` 或 `~/miniforge3/bin/python -m backend` 拉起托管后端。
- 退出应用时自动清理其托管启动的后端子进程。
