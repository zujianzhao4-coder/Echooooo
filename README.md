<div align="center">

<img src="docs/assets/echooooo-logo.png" width="112" height="112" alt="Echooooo Logo" />

# Echooooo

**本地优先的个人声音与随身硬件记忆工作台**

**A local-first voice, wearable hardware, and media memory studio for macOS.**

**简体中文** · [English](README_en.md)

[![License: MIT](https://img.shields.io/badge/License-MIT-0e8a7e.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/zujianzhao4-coder/Echooooo?color=1e2b58&label=Release)](https://github.com/zujianzhao4-coder/Echooooo/releases/latest)
[![Platform](https://img.shields.io/badge/Platform-macOS%20arm64%20%7C%20iOS%20%7C%20watchOS%20%7C%20ESP32-334155.svg)](#支持端与硬件接入)
[![CI](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml/badge.svg)](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml)

[界面预览](#界面预览) · [支持端与硬件](#支持端与硬件接入) · [转写与同步](#转写总结与知识库同步) · [安装上手](#安装与使用) · [系统架构](#系统架构) · [从源码构建](#从源码构建)

</div>

---

**Echooooo**（代码仓库目录名 `echo-bean`）是一套运行在本地的个人语音与媒体记忆系统。它把 Mac 麦克风、iPhone 与 Apple Watch、ESP32 / FoloToy 开源随身硬件、第三方录音文件以及视频/网页剪藏汇总到本机，使用离线语音模型完成转写与日报整理，并自动写入 **Obsidian**、**NotebookLM** 与 **Google Drive**。

所有录音、逐字稿与知识库文件默认保存在本地设备中，不依赖云端账号或订阅制服务。

> **Looking for English documentation?** Read the full English guide in **[README_en.md](README_en.md)**.
>
> Echooooo unifies Mac mic capture, iPhone & Apple Watch companion recording, FoloToy AI Passport / DIY ESP32 wearables, Plaud audio exports, and web/video clips into a local Mac hub powered by offline SenseVoice / Whisper ASR, cross-day Obsidian search (`⌘J`), and structured daily notes.

---

## 界面预览

<div align="center">
  <img src="docs/assets/preview_records.png" width="96%" alt="Echooooo v1.5.0 Records & Daily Summary Studio" />
</div>

| 设备接入与状态（Devices） | 知识库自动同步（Sync） | 模型与隐私设置（Settings） |
| :---: | :---: | :---: |
| ![设备视图](docs/assets/preview_devices.png) | ![同步视图](docs/assets/preview_sync.png) | ![设置视图](docs/assets/preview_settings.png) |

---

## 支持端与硬件接入

| 采集端 / 硬件 | 核心能力与通信方式 | 文档与源码 |
|---|---|---|
| **macOS 桌面工作台**（`Echooooo.app`） | 原生 SwiftUI + AppKit（Apple Silicon），支持麦克风实时录音、34 柱交互式声纹回放、全局拖拽导入音频（`.m4a`/`.mp3`/`.wav`/`.opus`/`.ogg`/`.aac`/`.flac`）、`⌘K` 搜索、`⌘V` 剪藏链接、12 周声纹热力图，以及 **`⌘J` 问问过去的自己**（联合检索语音记录与 Obsidian 笔记库） | [`mac-app/`](mac-app/README.md) |
| **FoloToy AI Passport**（`ESP32-C3` · 0 PSRAM） | 提供预编译固件 `Echooooo-AI-Passport-full.bin`（支持[网页一键刷机](docs/flasher/index.html)）。采用 120ms IMA-ADPCM 微帧流式传输（`< 40 KB` RAM），内置 **5 MB 片内 Flash 离线盲录仓**、**BLE 5.0 蓝牙直传 iPhone**（无 Wi-Fi 环境下连续录制并断连自动回退本地仓）、3 组 Wi-Fi 容灾、USB / 微信小程序 BLUFI / SoftAP 三合一配网与中文屏显 | [`firmware/folotoy-ai-passport/`](firmware/folotoy-ai-passport/README.md) · [`硬件指南`](docs/FOLOTOY_AI_PASSPORT.md) · [`提交指南`](docs/AI_PASSPORT_SUBMISSION_GUIDE.md) |
| **DIY ESP32 随身录音豆**（5 套硬件预设） | 基于 PlatformIO，支持 ESP32-C3 SuperMini + INMP441、M5Stack Atom Echo、ESP32-S3 + INMP441、Seeed XIAO ESP32S3 Sense 与 ESP32 WROOM-32；支持 Mac USB 串口一键配网、双 Wi-Fi 自动回退，以及双击切换 Auto-VAD 声控 / 按键启停模式 | [`firmware/esp32/`](firmware/esp32/README.md) · [`硬件手册`](docs/ESP32_HARDWARE.md) |
| **iPhone & Apple Watch**（`ios/`） | 独立可用的本地 VAD 录音、本地回放与重点打标；支持通过 CoreBluetooth 接收 AI Passport BLE 5.0 实时音频中继、`WatchConnectivity` 同步 Apple Watch 腕上录音、零订阅导入 Plaud / 语音备忘录文件、Bonjour 自动发现 Mac 回传，以及移动端「问问过去」。Releases 提供未签名 `Echooooo-iOS-unsigned.ipa` 供侧载 | [`ios/`](ios/README.md) |
| **Plaud 与监听目录** | 支持 `Plaud-AI/plaud-sdk-public` 开放协议抽象桥接（[`scripts/plaud_bridge.py`](scripts/plaud_bridge.py)），以及零配置的 `WatchFolderService` 监听本地/网盘录音导出目录（基于文件稳定检测与 SHA-256 去重） | [`adapters/plaud/`](adapters/plaud/README.md) · [`适配说明`](docs/PLAUD_ADAPTER.md) |
| **视频与网页剪藏 / Webhook** | 支持 `echobean://clip` URL Scheme、iOS 快捷指令与 `POST /api/ingest/webhook`；兼容 YouTube、Bilibili、抖音、小红书图文与通用网页（优先提取字幕，无字幕自动抽取音频转写） | [`shortcuts/`](shortcuts/EchoBean_Share_Guide.md) · [`API 契约`](docs/API_CONTRACT.md) |

---

## 转写、总结与知识库同步

| 模块 | 默认本机方案 | 可选扩展（BYOK / 云盘） |
|---|---|---|
| **语音识别（ASR）** | **SenseVoiceSmall int8**（约 `228.5 MB`，内置镜像一键下载至本地，断网可用）；Apple Silicon 上亦支持 **`mlx-whisper`**、**`whisper-cli`** 与 **`faster-whisper`**，配合 `ffmpeg` 人声滤波归一化与幻觉过滤 | 支持任意 OpenAI-Compatible `/audio/transcriptions` 接口，内置 **SiliconFlow**、**Groq**、**OpenAI** 预设与连通性测试 |
| **每日总结与问答（LLM）** | 未配置任何 API Key 时自动启用本地结构化总结兜底；支持 `⌘J` 跨天搜索语音转写与本地 Obsidian `.md` 笔记 | 支持 **DeepSeek**、**OpenAI**、**火山方舟（豆包）**、**通义千问**、**Moonshot Kimi** 及自定义兼容 `/chat/completions` 网关 |
| **笔记与文件同步** | **Obsidian Vault**（自动生成 `Daily/`、`Clips/`、`Sources/`，单文件严格控制在 `< 100 KB`）与 **NotebookLM**（日/周单文件导出） | **Google Drive** 双模同步（自动探测桌面端挂载盘或 `rclone` 同步至 `Echooooo/`）及自定义文件夹镜像 |

---

## 安装与使用

### 1. 下载桌面端与固件
前往 [**GitHub Releases**](https://github.com/zujianzhao4-coder/Echooooo/releases/latest) 获取最新构建产物：
- **`Echooooo-macOS-arm64.dmg`**：Apple Silicon Mac 独立安装包（内嵌 Python 运行时与 `ffmpeg`，无需预装 Homebrew 或 Conda）。
- **`Echooooo-AI-Passport-full.bin`**：FoloToy AI Passport（ESP32-C3）`0x0` 合并固件，可通过浏览器打开 [Web Flasher](docs/flasher/index.html) 或使用 `esptool` 刷入。
- **`Echooooo-iOS-unsigned.ipa`**：iPhone + Apple Watch 伴侣端无签名安装包，可使用 AltStore / SideStore / Sideloadly / TrollStore 侧载，或用 Xcode 编译源码。

### 2. 首次打开 macOS 应用（Gatekeeper 放行）
开源分发包使用本地 ad-hoc 签名。若系统提示「无法验证开发者」：
- 在「应用程序」中 **右键点击 `Echooooo.app` → 打开**（或在 **系统设置 → 隐私与安全性** 点击 **仍要打开**）；
- 或在终端执行：
  ```bash
  xattr -dr com.apple.quarantine /Applications/Echooooo.app
  ```

### 3. 首次启动向导
1. **选择笔记目录**：自动探测本机 Obsidian Vault（默认 `~/Documents/Obsidian Vault/Echooooo`），未检测到时保存至 `~/Documents/Echooooo`。
2. **准备本地语音模型**：自动检测本机离线模型，点击即可从镜像源下载 `SenseVoiceSmall int8`（`~228.5 MB`），或选择改用云端 API Key。
3. **试录与连接**：点击试录验证麦克风，或在连接 USB 串口时根据顶部弹窗一键写入 Wi-Fi 凭据配对 ESP32 / FoloToy 硬件。

<details>
<summary>默认配置、数据目录与旧版路径兼容</summary>

- **配置文件**：`~/.config/echooooo/config.json`（模板见 [`config.example.json`](config.example.json)）
- **运行数据与音频缓存**：`~/.local/share/echooooo/`
- **语音模型目录**：`~/.cache/echooooo/models/`
- **Obsidian / NotebookLM 默认输出**：`~/Documents/Obsidian Vault/Echooooo`、`~/Documents/Echooooo/NotebookLM`
- **向后兼容**：自动兼容旧版 `~/.config/echobean/`、`~/.local/share/echobean/`、`~/.cache/echobean/models/`、`echobean://` URL Scheme 与 `_echobean._tcp` Bonjour 服务发现。

</details>

---

## 系统架构

```mermaid
flowchart LR
    subgraph L1["采集端与外部来源"]
        MIC["Mac 麦克风 / 音频拖拽"]
        PASSPORT["FoloToy AI Passport (BLE 5.0 / Wi-Fi / 5MB 离线仓)"]
        ESP["DIY ESP32-S3 / C3 / XIAO"]
        IOS["iPhone & Apple Watch"]
        PLAUD["Plaud & Watch Folder"]
        CLIP["视频与网页剪藏 (echobean://clip)"]
    end

    subgraph L2["Mac 本地后端 (FastAPI + Bonjour)"]
        API["统一接入 (/api/devices/*, /api/ingest/*, /ws/ingest/stream)"]
        ASR["离线转写 (SenseVoiceSmall / MLX Whisper) 或 BYOK"]
        INDEX["日报提炼 & Ask My Echoes 联合检索"]
    end

    subgraph L3["本地知识库与多端同步"]
        OBS["Obsidian Vault (Daily / Clips / Sources)"]
        NLM["NotebookLM 日/周导出"]
        GDRV["Google Drive (Desktop + rclone)"]
    end

    MIC --> API
    PASSPORT --> API
    PASSPORT -.->|"BLE 5.0 中继"| IOS
    ESP --> API
    IOS --> API
    PLAUD --> API
    CLIP --> API
    API --> ASR --> INDEX
    INDEX --> OBS
    INDEX --> NLM
    OBS --> GDRV
    NLM --> GDRV
```

接口契约与详细架构说明请参阅 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)、[`docs/API_CONTRACT.md`](docs/API_CONTRACT.md) 与 [`docs/ESP32_PROTOCOL.md`](docs/ESP32_PROTOCOL.md)。

---

## 从源码构建

### 运行本地后端与打包 Mac 客户端

```bash
# 1. 启动本地 FastAPI 后端（默认监听 127.0.0.1:8765 并开启 Bonjour 发现）
python3 -m backend

# 2. 编译并启动开发版 Echooooo.app
bash mac-app/build_app.sh && open dist/Echooooo.app

# 3. 打包自包含分发版 DMG（内嵌 PyInstaller 运行时与独立 ffmpeg）
bash mac-app/build_dmg.sh
```

### 构建 iOS / watchOS 与硬件固件

```bash
# iOS & Apple Watch 工程生成与 Core 单测
swift test --package-path ios/EchoBeanCore
cd ios && xcodegen generate && open EchoBean.xcodeproj

# FoloToy AI Passport 固件（ESP-IDF v5.5.3）
cd firmware/folotoy-ai-passport && idf.py set-target esp32c3 && idf.py build

# DIY ESP32 固件（PlatformIO，示例为 ESP32-C3 SuperMini + INMP441）
cd firmware/esp32 && pio run -e esp32c3_supermini_inmp441 -t upload
```

### 测试与硬件模拟

```bash
# 运行端到端后端测试
python3 -m pytest -v tests/test_backend_e2e.py

# 无实体开发板时的全链路硬件仿真
python3 scripts/simulate_hardware.py --mode all
python3 scripts/simulate_hardware.py --mode folotoy
```

---

## 仓库目录与开源边界

```text
echo-bean/
├── mac-app/                    # 原生 SwiftUI macOS 工作台与 .dmg 打包脚本
├── backend/                    # FastAPI 服务、Bonjour、离线 ASR、日报总结、Ask 联合检索与同步导出
├── ios/                        # iPhone + Apple Watch 原生伴侣端与 EchoBeanCore SwiftPM 包
├── firmware/
│   ├── folotoy-ai-passport/    # ESP32-C3 (0 PSRAM) 固件：BLE 5.0 + 5MB 离线仓 + ADPCM + CJK UI
│   └── esp32/                  # PlatformIO 固件（支持 5 款 DIY ESP32 开发板）
├── adapters/                   # Plaud 开放协议适配层与 Watch Folder 监听服务
├── scripts/                    # 硬件全链路模拟器与 Plaud 桥接脚本
├── shortcuts/                  # iOS 快捷指令剪藏配置与说明
├── docs/                       # 架构设计、API 契约、硬件指南与 Web Flasher
└── tests/                      # 后端与 Plaud 桥接自动化测试
```

本项目采用 [**MIT License**](LICENSE) 开源。为遵守第三方厂商协议，仓库内**不包含**任何闭源商业 SDK 二进制包（如 Plaud Partner `.xcframework` / `.aar`）以及个人密钥、凭据或本地配置文件。相关扩展仅提供开源协议抽象与配置模板，详见 [`CONTRIBUTING.md`](CONTRIBUTING.md)、[`CHANGELOG.md`](CHANGELOG.md) 与 [`SECURITY.md`](SECURITY.md)。
