# EchoBean (录音豆) macOS 原生客户端

基于 **SwiftUI + AppKit + CoreImage + Network** 构建的原生 macOS 14+ 桌面控制台与菜单栏常驻应用（`录音豆.app`）。

## 目录结构

- `EchoBeanMac/`：SwiftPM 工程（不依赖 Xcode.app，CommandLineTools 即可编译）
- `generate_icon.py`：生成高分辨率渐变压克力声波豆角图标（`.iconset`）
- `build_app.sh`：编译 release 二进制、生成 `AppIcon.icns`、组装 `dist/录音豆.app` 并执行 ad-hoc 签名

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
