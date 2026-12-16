<div align="center">

# Echooooo

**面向开源硬件与随身录音设备的「本地 ¥0 AI 记忆中枢」**

把 **FoloToy AI Passport**、**¥25–¥60 DIY ESP32**、**Plaud 录音卡**、任意录音笔与视频剪藏统一沉淀进本地 **SenseVoice + Obsidian / NotebookLM / Google Drive**。

[![License: MIT](https://img.shields.io/badge/License-MIT-10b981.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS%20arm64%20%7C%20ESP32%20%7C%20Plaud%20%7C%20FoloToy-111827.svg)](#硬件生态矩阵hardware-ecosystem)
[![CI](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml/badge.svg)](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml)
[![Download DMG](https://img.shields.io/badge/Releases-Echooooo--macOS--arm64.dmg-4f46e5.svg)](https://github.com/zujianzhao4-coder/Echooooo/releases/latest)

[为什么选 Echooooo](#-为什么选择-echooooo) · [30 秒上手](#-30-秒下载-dmg-上手quickstart) · [模型与 API 矩阵](#-模型下载与-api-接入矩阵local--byok) · [硬件生态](#-硬件生态矩阵hardware-ecosystem) · [系统架构](#-系统架构architecture) · [开发者指南](#-开发者构建与贡献指南)

</div>

**Echooooo** 是一个面向普通用户与开源硬件玩家的本地优先（Local-First）个人声音与视频知识库桌面应用（仓库目录保留 `echo-bean`）：将 Mac 麦克风、音频文件、随身录音卡、ESP32 / FoloToy 开源硬件以及视频/网页剪藏统一沉淀为结构化日报，并自动同步至 **Obsidian**、**Google Drive** 与 **NotebookLM**。

---

## 💡 为什么选择 Echooooo

1. **让开源硬件真正长出生产力**：**FoloToy AI Passport**（支持 [`ai-passport.folotoy.cn`](https://ai-passport.folotoy.cn/account/) 社区与 Release 合并固件 `Echooooo-AI-Passport-full.bin` 一键刷机、SoftAP 配网 + mDNS `_echobean._tcp` 自动找 Mac + 屏幕实时状态/回显）与 **¥25–¥60 DIY ESP32**，从此不再吃灰、不再「聊完即焚」，直接化身每天随身佩戴的 AI 记忆工牌。
2. **打破 Plaud / 录音设备订阅绑架**：硬件买断后**永远 ¥0 月费**，无需为转写时长或云端 AI 纪要续费；所有原始音频、逐字稿与结构化 Markdown 日报 100% 留在你自己的 Mac 本地。
3. **Mac 为算力与知识库主场，手机无需上架 App Store**：随身靠硬件盲操采集（`OK` 录停、`UP` 标高光、`DOWN` 分段刷新），Mac 负责离线模型推理与 Obsidian / NotebookLM 知识图谱沉淀；同时在 [**Releases**](https://github.com/zujianzhao4-coder/Echooooo/releases/latest) 额外提供无签名 iOS 安装包（`Echooooo-iOS-unsigned.ipa`）与 [`ios/`](ios/) 源码给极客自行侧载折腾。

---

## 📸 产品截图预览（Preview）

| 记录（Records · 录音 / 拖拽 / 日报） | 设备（Devices · 硬件接入与自动同步） |
| :---: | :---: |
| ![Echooooo 记录视图](docs/assets/preview_records.png) | ![Echooooo 设备视图](docs/assets/preview_devices.png) |
| **同步（Sync · Obsidian / 云盘 / NotebookLM）** | **设置（Settings · 离线转写 / AI 总结 / 隐私）** |
| ![Echooooo 同步视图](docs/assets/preview_sync.png) | ![Echooooo 设置视图](docs/assets/preview_settings.png) |

---

## ⚡ 30 秒下载 `.dmg` 上手（Quickstart）

### 1. 下载并安装 `Echooooo.app`
1. 前往 [**Releases**](https://github.com/zujianzhao4-coder/Echooooo/releases/latest) 下载最新的 `Echooooo-macOS-arm64.dmg`（Apple Silicon 原生构建，内嵌独立 Python 运行时与 `ffmpeg`，**无需预先安装 Homebrew / Conda**）。
   - 配套发布的硬件固件与可选侧载包也在同一 Release 页面提供：`Echooooo-AI-Passport-full.bin`（FoloToy AI Passport `0x0` 合并固件）与 `Echooooo-iOS-unsigned.ipa`（无签名 iOS 伴侣端）。
2. 双击挂载 `.dmg` 镜像，将 **`Echooooo.app`** 拖入 **`Applications`（应用程序）** 文件夹。

### 2. Gatekeeper 首次打开（1 步放行）
开源分发版本采用 ad-hoc 本地签名（未绑定付费 Apple 公证证书）。首次打开若系统提示无法验证开发者：
- **图形界面**：在「应用程序」中 **右键点击（或按住 `Control` 点击）`Echooooo.app` → 选择「打开」**；或在 **系统设置 → 隐私与安全性** 底部点击 **「仍要打开」**。
- **终端一行命令**：
  ```bash
  xattr -dr com.apple.quarantine /Applications/Echooooo.app
  ```

### 3. 跟随 3 步新手引导完成初始化（Welcome Wizard）
首次启动 `Echooooo.app` 将自动弹出 3 步新手引导（后续随时可在 **「设置 → 高级设置 → 重新打开新手引导」** 重开）：

1. **Step 1 · 选择笔记保存位置**：自动探测本机 Obsidian Vault（默认 `~/Documents/Obsidian Vault/Echooooo`），未检测到时默认保存至 `~/Documents/Echooooo`，一键确认或点击「更改位置」。
2. **Step 2 · 准备免费本地语音识别**：自动检测本地离线语音模型；未下载时点击即可一键下载 `SenseVoiceSmall int8` 模型（约 `228.5 MB`，优先走 `hf-mirror.com` 国内镜像，**`¥0` 完全本地离线运行**）并展示实时进度条，或选择「改用云端密钥跳过下载」。
3. **Step 3 · 3 秒试录体验**：点击麦克风试录一句话即可实时查看转写结果，点击 **「开始使用 Echooooo」** 正式进入主界面。

<details>
<summary>默认数据目录、配置文件与旧版本兼容说明</summary>

- **Obsidian Vault**：`~/Documents/Obsidian Vault/Echooooo`（输出 `Daily/`、`Clips/`、`Sources/`，单文件严格 `< 100 KB`）
- **NotebookLM 导出目录**：`~/Documents/Echooooo/NotebookLM`
- **Google Drive 云端目录**：`Echooooo`（支持 Google Drive 桌面盘自动探测与 `rclone` 双模同步）
- **配置与本地缓存**：`~/.config/echooooo/config.json`、`~/.local/share/echooooo/`、`~/.cache/echooooo/models/`
- **配置模板**：可参考 [`config.example.json`](config.example.json) 按需自定义。
- **向后兼容**：同时兼容旧版 `~/.config/echobean/`、`~/.local/share/echobean/`、`~/.cache/echobean/models/`、`echobean://` URL Scheme 以及 `_echobean._tcp` Bonjour 服务发现，已有录音记录与模型缓存零迁移成本。

</details>

---

## 🧠 模型下载与 API 接入矩阵（Local + BYOK）

### 没有本地语音模型？一键镜像下载（无需命令行 / 科学上网）
- Echooooo 内置 `GET /api/models/status` 与 `POST /api/models/download` 接口（在 Mac 端「新手引导」或「设置 → 语音转文字 → 一键准备」直接触发）。
- 下载默认优先走 **`hf-mirror.com` 国内镜像**（自动拉取 `model.int8.onnx` + `tokens.txt`，合计约 **`228.5 MB`** 的 `SenseVoiceSmall int8`），自动原子替换落盘至 `~/.cache/echooooo/models/sensevoice-small/`；下载完成后**断网即可 ¥0 转写**。
- 在 Mac（Apple Silicon）上还支持切换或自动回退 **`mlx-whisper`**、**`whisper-cli`**（`whisper.cpp` Metal）与 **`faster-whisper`**。

### 想用自己的 API Key（BYOK）？全兼容 OpenAI-Compatible

| 能力模块 | 运行模式 | 支持引擎 / 服务商 | 接口地址 / 模型示例 | 特性与兜底 |
|---|---|---|---|---|
| **本地语音转写**（Local ASR · `¥0`） | 完全离线本机推理 | **SenseVoiceSmall int8**（默认，一键下载）<br>**mlx-whisper** · **whisper-cli** · **faster-whisper** | `sensevoice-small`（228.5 MB）<br>`mlx-community/whisper-large-v3-turbo-q4` | `ffmpeg` 人声滤波归一化 + 3 层防幻觉拦截，中英混读自带标点 |
| **云端语音转写**（Cloud ASR · BYOK） | `/audio/transcriptions` | **SiliconFlow**（预设）<br>**Groq**（预设）<br>**OpenAI**（预设）<br>**任意 OpenAI-Compatible 网关** | `https://api.siliconflow.cn/v1` (`FunAudioLLM/SenseVoiceSmall`)<br>`https://api.groq.com/openai/v1` (`whisper-large-v3-turbo`)<br>`https://api.openai.com/v1` (`gpt-4o-mini-transcribe`) | 内置 `POST /api/asr/test` 连通性与延迟测试，随时切换 |
| **AI 每日总结**（LLM · BYOK / 离线兜底） | `/chat/completions` | **DeepSeek**（预设）<br>**OpenAI**（预设）<br>**豆包（火山方舟 Ark）**<br>**通义千问（DashScope）**<br>**Kimi（Moonshot）** 及任意兼容接口 | `https://api.deepseek.com/v1` (`deepseek-chat`)<br>`https://ark.cn-beijing.volces.com/api/v3`<br>`https://dashscope.aliyuncs.com/compatible-mode/v1`<br>`https://api.moonshot.cn/v1`<br>`https://api.openai.com/v1` (`gpt-4o-mini`) | 设置页选「自定义」填入 Base URL、模型名与 Key 即可；内置 `POST /api/llm/test` 测试；**不填 Key 自动走离线结构化总结兜底** |

---

## 🧩 硬件生态矩阵（Hardware Ecosystem）

| 接入方式 | 代表设备 / 来源 | 传输与去重机制 | 文档与入口 |
|---|---|---|---|
| **Mac 原生麦克风** | MacBook / 外接麦克风（`AVAudioEngine`） | 本地实时录音、波形电平展示、一键高光标记 | [`mac-app/`](mac-app/) |
| **全局音频拖拽导入** | `.m4a` / `.mp3` / `.wav` / `.opus` / `.ogg` / `.aac` / `.flac` | 窗口任意位置拖入自动归一化并进入转写队列 | [`mac-app/README.md`](mac-app/README.md) |
| **Watch Folder 自动监听** | 录音笔导出目录 / 网盘同步文件夹 | `WatchFolderService` 稳定性检查 + 文件 **SHA-256** 内容去重 | [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md) |
| **FoloToy AI Passport** | `ESP32-C3`（8MB Flash，**0 KB PSRAM**，ES8311 + CW2017 + ST7789P3） | 120ms 微帧（`960 B`）4:1 IMA-ADPCM 直推 `WS /ws/ingest/stream`（`< 40 KB` RAM）；Release 固件 `Echooooo-AI-Passport-full.bin` 支持 SoftAP 配网（`Echooooo-Passport` / `192.168.4.1`）+ mDNS `_echobean._tcp` + 屏幕实时状态/回显 + 三键高光/刷新 | [`firmware/folotoy-ai-passport/`](firmware/folotoy-ai-passport/) · [`docs/FOLOTOY_AI_PASSPORT.md`](docs/FOLOTOY_AI_PASSPORT.md) · [`AI Passport 上架指南`](docs/AI_PASSPORT_SUBMISSION_GUIDE.md) |
| **ESP32-S3 / XIAO Sense** | `ESP32-S3 + INMP441` / `XIAO ESP32S3 Sense` / `ESP32`（¥25–¥60） | Wi-Fi `POST /api/ingest/audio` + `(session_id, seq)` 幂等重试 + 端侧 RMS 静音过滤 + 按键高光 | [`firmware/esp32/`](firmware/esp32/) · [`docs/ESP32_HARDWARE.md`](docs/ESP32_HARDWARE.md) |
| **Plaud Note / NotePin** | Track A 合作 SDK Bridge / Track B 导出目录 | `POST /api/integrations/plaud/token` + `POST /api/ingest/file`（`hardware_file_id` + `safe_to_delete` 确认） | [`adapters/plaud/`](adapters/plaud/) · [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md) |
| **Webhook 与双轨剪藏** | Raycast / n8n / 抖音 / B站 / YouTube / 小红书 / 网页 | `POST /api/ingest/webhook` 与 `echobean://clip`（字幕优先，无字幕抽音频本地转写，图文直提） | [`docs/API_CONTRACT.md`](docs/API_CONTRACT.md) · [`shortcuts/EchoBean_Share_Guide.md`](shortcuts/EchoBean_Share_Guide.md) |
| **Omi BLE & iPhone 伴侣端** | `BasedHardware/omi` BLE 穿戴 / 可选无签名 `.ipa`（`Echooooo-iOS-unsigned.ipa`） | BLE Opus 帧中继至 `WS /ws/ingest/stream`；iPhone 端支持 Bonjour `_echobean._tcp` 自动回传与侧载 | [`docs/ESP32_PROTOCOL.md`](docs/ESP32_PROTOCOL.md) · [`ios/`](ios/) |

---

## 🧭 产品设计原则（Product Philosophy）

1. **主链路零卡点优先**：先把核心路径（录音/采集 → 本地高精度转写 → 结构化总结 → 知识库沉淀）真实跑通、不卡死、不依赖复杂外部环境。
2. **以产品经理视角做人体工学极简交互**：高频主动作（录音、拖拽导入、每日总结、一键同步）触手可及，低频配置按需渐进展示，消除冗余选择与重复按钮。
3. **面向终端用户零工程术语**：主界面只使用自然语言表达，将 `PCM / ADPCM / WebSocket / VAD / SDK / rclone` 等底层实现细节严格收敛至「开发者与高级设置」折叠层。

---

## 🏗 系统架构（Architecture）

```mermaid
flowchart LR
    subgraph L1["硬件与多端采集"]
        MIC["Mac 原生麦克风 & 音频拖拽"]
        PASSPORT["FoloToy AI Passport (ESP32-C3 0-PSRAM)"]
        ESP["ESP32-S3 / XIAO Sense (I2S / PDM)"]
        PLAUD["Plaud Note / NotePin & Watch Folder"]
        CLIP["Webhook & 视频/网页剪藏 (echobean://clip)"]
    end

    subgraph L2["Mac 本地后端 (FastAPI + Bonjour)"]
        API["统一接入总线 (/api/devices/*, /api/ingest/*, /ws/ingest/stream)"]
        ASR["本地 ¥0 转写 (SenseVoiceSmall int8 / MLX Whisper) 或 BYOK 云端 ASR"]
        LLM["结构化日报 (OpenAI-Compat BYOK / dsh / 离线兜底)"]
    end

    subgraph L3["个人知识库沉淀"]
        OBS["Obsidian Vault (Daily / Clips / Sources, < 100KB)"]
        NLM["NotebookLM (日/周单文件导出)"]
        GDRV["Google Drive 双模同步 (Desktop + rclone -> Echooooo/)"]
    end

    MIC --> API
    PASSPORT --> API
    ESP --> API
    PLAUD --> API
    CLIP --> API
    API --> ASR --> LLM
    LLM --> OBS
    LLM --> NLM
    OBS --> GDRV
    NLM --> GDRV
```

更完整的分层设计与接口约定请阅读 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) 与 [`docs/API_CONTRACT.md`](docs/API_CONTRACT.md)。

---

## 📁 项目目录结构（Project Layout）

```text
echo-bean/                              # 本地代码仓库目录（产品品牌：Echooooo）
├── .github/
│   ├── ISSUE_TEMPLATE/                 # Bug 反馈与功能建议模板
│   └── workflows/                      # ci.yml（隐私/Python/macOS 测试）与 release-macos.yml（标签自动发版）
├── adapters/
│   ├── plaud/                          # Plaud SDK 开源协议抽象 & plaud_bridge.py（零闭源二进制）
│   └── watch_folder/                   # WatchFolderService（稳定检测 + SHA-256 去重）
├── backend/                            # FastAPI + Bonjour + 可插拔 ASR + 设备注册 + 多端导出
├── docs/                               # 架构、API 契约、硬件指南、AI Passport 发布指南与预览截图 assets/
├── firmware/
│   ├── esp32/                          # PlatformIO / Arduino IDE 固件（ESP32-S3 / XIAO PDM / ESP32）
│   └── folotoy-ai-passport/            # ESP-IDF 0-PSRAM 120ms ADPCM 组件与示例工程
├── ios/                                # [可选伴侣端] iPhone 原生 SwiftUI 工程 + EchoBeanCore SwiftPM 单测
├── mac-app/                            # Echooooo 原生 SwiftUI + AppKit 工作台与 .dmg 打包脚本
├── scripts/                            # simulate_hardware.py 硬件端到端模拟器
├── shortcuts/                          # iOS 快捷指令分享菜单一键入库指南
├── tests/                              # 后端端到端集成测试
├── CHANGELOG.md                        # 版本变更日志
├── CONTRIBUTING.md                     # 开发环境、提交规范与贡献指南
├── SECURITY.md                         # 本地隐私保障与漏洞披露策略
├── config.example.json                 # 配置文件模板
└── LICENSE                             # MIT 开源协议
```

---

## 🛠 开发者构建与贡献指南

### Release 分发产物说明
在 [**GitHub Releases**](https://github.com/zujianzhao4-coder/Echooooo/releases/latest) 中提供以下预构建产物：
- **`Echooooo-macOS-arm64.dmg`**：Apple Silicon Mac 自包含桌面端（内置 Python 运行时与 `ffmpeg`）。
- **`Echooooo-AI-Passport-full.bin`**：FoloToy AI Passport `0x0` 单文件合并固件（支持 [`ai-passport.folotoy.cn`](https://ai-passport.folotoy.cn/account/) 社区平台或 `esptool` 一键烧录，详细提交与配网指引见 [`docs/AI_PASSPORT_SUBMISSION_GUIDE.md`](docs/AI_PASSPORT_SUBMISSION_GUIDE.md)）。
- **`Echooooo-iOS-unsigned.ipa`**：可选 iPhone 伴侣端无签名打包产物，极客可通过 AltStore / SideStore / TrollStore 自行侧载，或直接用个人 Apple ID 在 Xcode 编译 [`ios/`](ios/) 源码。

### 从源码启动与打包

```bash
# 1. 直接运行本地 FastAPI 后端（监听 8765 并开启 Bonjour 发现）
~/miniforge3/bin/python -m backend

# 2. 编译开发版 Echooooo.app 并启动
bash mac-app/build_app.sh && open dist/Echooooo.app

# 3. 构建完全自包含的发布版 .dmg（内嵌 PyInstaller 运行时与独立 ffmpeg）
bash mac-app/build_dmg.sh
```

### 硬件端到端模拟与自动化测试

```bash
# 1. 硬件端到端全链路模拟（自动合成语音并校验 ESP32 / FoloToy / Plaud / Watch Folder）
python3 scripts/simulate_hardware.py --mode all
python3 scripts/simulate_hardware.py --mode folotoy

# 2. 后端端到端集成测试
~/miniforge3/bin/python -m pytest -v tests/test_backend_e2e.py

# 3. iOS Core SwiftPM 单元测试 & Mac App 编译检查
swift test --package-path ios/EchoBeanCore
swift build --package-path mac-app/EchoBeanMac -c release
```

欢迎提交 Issue 或 Pull Request！提交前请先阅读 [**贡献指南 (CONTRIBUTING.md)**](CONTRIBUTING.md)、[**变更日志 (CHANGELOG.md)**](CHANGELOG.md) 与 [**安全策略 (SECURITY.md)**](SECURITY.md)。

---

## 📜 开源协议与第三方 SDK 边界声明

本项目基于 [**MIT License**](LICENSE) 开源。为严格遵守第三方厂商许可协议，闭源商业 SDK 二进制包（如 Plaud Partner `.framework` / `.xcframework` / `.aar`）以及个人 API 密钥、本地路径等敏感信息**严禁提交至本仓库**；仓库仅提供开源协议抽象与配置模板，详见 [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md) 与 [`SECURITY.md`](SECURITY.md)。
