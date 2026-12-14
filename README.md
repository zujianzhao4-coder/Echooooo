# Echooooo

> **ESP32 + Plaud + Any Audio Hardware → Local ¥0 SenseVoice ASR + DeepSeek Daily Digest → Obsidian / Google Drive / NotebookLM**

**Echooooo** 是一个面向开源硬件与本地 AI 工作流的个人声音与视频知识库套件（本地代码仓库目录保留为 `echo-bean`）：**硬件自由接入、本地零成本高精度转写、结构化日报提炼、自动落盘多端知识库**。

---

## 产品设计原则（Product Philosophy）

1. **主链路零卡点优先**：先把 Echooooo 核心路径（录音/采集 → 本地高精度转写 → 总结 → 知识同步）真实跑通、不卡死、不依赖复杂环境；
2. **以产品经理视角做人体工学极简交互**：高频主动作触手可及，低频配置按需渐进展示，减少冗余选择与重复按钮；
3. **面向终端用户零工程术语**：所有面向用户的主界面只用自然人话，把 `PCM/ADPCM/WebSocket/VAD/SDK/rclone` 等底层技术细节严格收纳到「开发者与高级设置」折叠层，让每个普通用户和客户都能 10 秒上手、好用爱用。

---

## 系统架构

```mermaid
flowchart LR
    subgraph HW["硬件与多端采集"]
        ESP["ESP32-S3 / XIAO Sense (I2S / PDM + RMS VAD)"]
        PASSPORT["FoloToy AI Passport (ESP32-C3 0-PSRAM, ES8311 + ADPCM)"]
        OMI["Omi / BLE 可穿戴 (Opus 中继)"]
        PLAUD["Plaud Note / NotePin (SDK / 导出文件)"]
        WF["录音笔 / 本地音频目录 (Watch Folder)"]
        CLIP["抖音 / B站 / YouTube / 小红书 (echobean://clip)"]
        IOS["iPhone Companion App (可选, 0付费Capability)"]
    end

    subgraph CORE["Mac 本地后端 (FastAPI + Bonjour)"]
        API["统一采集与设备管理 (/api/devices/*, /api/ingest/*, /ws/ingest/stream)"]
        ASR["本地 ¥0 转录 (SenseVoiceSmall / MLX Whisper / whisper-cli) 或云端 API"]
        LLM["DeepSeek 日报总结 (dsh / API / 离线兜底)"]
    end

    subgraph KB["个人知识库沉淀"]
        OBS["Obsidian Vault (Daily / Clips / Sources, < 100KB)"]
        GDRV["Google Drive 双模同步 (Desktop + rclone)"]
        NLM["NotebookLM (日/周高信噪比单文件)"]
    end

    ESP --> API
    PASSPORT --> API
    OMI --> API
    PLAUD --> API
    WF --> API
    CLIP --> API
    IOS --> API
    API --> ASR --> LLM
    LLM --> OBS
    LLM --> NLM
    OBS --> GDRV
    NLM --> GDRV
```

---

## 硬件与数据源支持矩阵

| 接入方式 | 典型设备 / 来源 | 传输协议与去重机制 | 文档与入口 |
|---|---|---|---|
| **ESP32-S3 + INMP441 / XIAO PDM** | ¥25–¥60 自组领夹或桌面节点 | Wi-Fi `POST /api/ingest/audio` + `(session_id, seq)` 幂等；端侧 RMS 静音过滤 + 按键高光 | [`firmware/esp32/`](firmware/esp32/) · [`docs/ESP32_HARDWARE.md`](docs/ESP32_HARDWARE.md) |
| **FoloToy AI Passport (ESP32-C3 无 PSRAM)** | FoloToy AI Passport 透明铭牌（8MB Flash + ES8311 + CW2017 + ST7789P3） | 120ms 微帧 4:1 IMA-ADPCM (`960B`) 直推 `WS /ws/ingest/stream`（<40KB RAM）+ `GPIO0` 三键高光/刷新 + CW2017 电量 | [`firmware/folotoy-ai-passport/`](firmware/folotoy-ai-passport/) · [`docs/FOLOTOY_AI_PASSPORT.md`](docs/FOLOTOY_AI_PASSPORT.md) |
| **Omi / BLE 穿戴硬件** | `BasedHardware/omi` 类 BLE 设备 | BLE Opus 帧中继至 `WS /ws/ingest/stream` 或 `POST /api/ingest/audio` (`codec=opus`) | [`docs/ESP32_HARDWARE.md`](docs/ESP32_HARDWARE.md) · [`docs/ESP32_PROTOCOL.md`](docs/ESP32_PROTOCOL.md) |
| **Plaud SDK / Bridge (Track A)** | Plaud Note / NotePin（合作开发） | `POST /api/integrations/plaud/token` + `POST /api/ingest/file` (`hardware_file_id` + `safe_to_delete` 确认) | [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md) |
| **Watch Folder (Track B / 零资质)** | Plaud 导出目录 / USB 录音笔 / 网盘同步文件夹 | `WatchFolderService` 轮询 + 文件 **SHA-256** 内容去重 | [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md) |
| **双轨视频剪藏** | 抖音、B站、YouTube、小红书、网页 | `echobean://clip` → `yt-dlp` 字幕优先，无字幕抽音频本地转录 | [`shortcuts/EchoBean_Share_Guide.md`](shortcuts/EchoBean_Share_Guide.md) |
| **iOS App `[Optional Companion App]`** | iPhone（个人免费 Apple ID 可直装） | 0 付费 Capability + Bonjour `_echobean._tcp` 自动同步 | [`ios/`](ios/) |

---

## 3 步快速开始

### Step 1：获取并启动 Echooooo Mac 端服务（支持 `.dmg` 一键安装）

- **方式 A：一键下载 `.dmg` 安装（陌生 Mac 双击即用，含 Gatekeeper 首次打开指引）**
  1. 下载发行版 `Echooooo-macOS-arm64.dmg` 并双击挂载，将 `Echooooo.app` 拖入「应用程序」目录（如 `~/Applications/Echooooo.app` 或 `/Applications/Echooooo.app`）。安装包内已自带精简 Python 运行时与离线转写引擎依赖，无需手动装环境；首次启动可在应用内通过模型管理向导一键下载 SenseVoice 语音模型（对应 `GET /api/models/status` / `POST /api/models/download`）。
  2. **Gatekeeper 首次打开指引**（开源版采用 ad-hoc 签名，未购买 Apple 付费公证证书）：
     - 若双击提示「无法验证开发者」或「无法打开」：右键（或按住 `Control` 点击）`Echooooo.app` → 选择 **打开**；或进入 **系统设置 → 隐私与安全性** 底部点击 **仍要打开**。
     - 也可直接在终端执行一行命令解除隔离属性后双击运行：
       ```bash
       xattr -dr com.apple.quarantine ~/Applications/Echooooo.app
       ```

```bash
# 方式 B：直接运行本地 FastAPI 后端（默认监听 8765 并开启 Bonjour 发现）
~/miniforge3/bin/python -m backend

# 方式 C：从源码编译并启动 Echooooo 原生 macOS 工作台（自动托管后端）
bash mac-app/build_app.sh && open dist/Echooooo.app
```

可选配置与向后兼容说明：
- 本地仓库目录保留为 `echo-bean`；运行数据目录 `~/.local/share/echobean/`、配置文件 `~/.config/echobean/config.json`、离线模型缓存 `~/.cache/echobean/models/`、健康检查 `"service": "echobean-backend"` 以及 `echobean://` URL Scheme 均 100% 向后兼容，已有录音记录与 228MB SenseVoice 缓存零迁移成本。
- 复制 [`config.example.json`](config.example.json) 到 `~/.config/echobean/config.json`，即可按需调整 Obsidian Vault、NotebookLM 导出目录、Google Drive、Watch Folder、Plaud Partner 凭据或云端 ASR/DeepSeek 密钥。

### Step 2：接入任意硬件或音频目录

- **FoloToy AI Passport (ESP32-C3 无 PSRAM)**：在 `firmware/folotoy-ai-passport/` 执行 `idf.py set-target esp32c3 && idf.py menuconfig` 配置 Wi-Fi 与 Mac IP 后 `idf.py build flash monitor`。专为 0 PSRAM 优化的 120ms IMA-ADPCM 微帧推流（<40KB RAM），`OK` 键启停录音、`UP` 键高光打标、`DOWN` 键立即提交转写（详见 [`docs/FOLOTOY_AI_PASSPORT.md`](docs/FOLOTOY_AI_PASSPORT.md)）。
- **ESP32-S3 / XIAO Sense 开源录音节点**：复制 `firmware/esp32/include/config.example.h` 为 `config.h`，填入 Wi-Fi 与 Mac 局域网 IP 后执行 `pio run -e esp32s3_inmp441 -t upload`（详见 [`docs/ESP32_HARDWARE.md`](docs/ESP32_HARDWARE.md)）。
- **Plaud / USB 录音笔 / 个人导出目录**：在 Mac 端或通过 `PUT /api/watch-folder/config` 添加监听目录即可自动同步（详见 [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md)）。
- **iPhone `[Optional Companion App]`**：打开 `ios/EchoBean.xcodeproj` 选个人免费 Apple ID (`Personal Team`) 按 `Cmd + R` 安装，全程 **0 付费 Capability**（`EchoBean.entitlements` 为空），支持 SideStore / AltStore 7 天免线续签。

### Step 3：自动转写与知识库沉淀

- **本地 ¥0 ASR**：主力采用 **阿里 SenseVoiceSmall**（`sherpa-onnx` int8 推理，低发热自带中文标点），前置 `ffmpeg` 人声滤波归一化与 3 层防幻觉拦截；支持热切换 `mlx-whisper`、`whisper-cli` 或 SiliconFlow / Groq / OpenAI 兼容网关。
- **每日 AI 总结**：优先调用 `dsh` / DeepSeek API 生成结构化日报，并保留离线结构化总结兜底。
- **多端导出**：自动生成 Obsidian `Daily/`、`Clips/`、`Sources/`（单文件 `< 100KB`）、NotebookLM 日/周单文件，并支持 Google Drive 桌面盘 + `rclone` 双模同步。

---

## 硬件端到端模拟与测试验收

无需实体开发板即可在本地一键验证 ESP32 分片幂等、Plaud `safe_to_delete` 整段同步与 Watch Folder SHA-256 去重：

```bash
# 1. 运行硬件端到端模拟器（自动合成中文语音并验证 ESP32/FoloToy/Plaud/WatchFolder 全链路）
python3 scripts/simulate_hardware.py --mode all

# 单独验证 FoloToy AI Passport（120ms 4:1 IMA-ADPCM WS 推流 + UP 高光 + DOWN flush）
python3 scripts/simulate_hardware.py --mode folotoy

# 2. 后端集成测试（真实中文语音合成 -> 本地 ASR -> 视频剪藏 -> Obsidian & NotebookLM 导出）
~/miniforge3/bin/python -m pytest -v tests/test_backend_e2e.py

# 3. iOS 核心包单测（VAD / URL Scheme / 离线队列）
swift test --package-path ios/EchoBeanCore
```

---

## 目录结构

```text
echo-bean/                      # 本地代码仓库目录保留为 echo-bean（产品品牌：Echooooo）
├── firmware/
│   ├── esp32/                  # PlatformIO + Arduino IDE 参考固件 (ESP32-S3 / XIAO PDM / ESP32)
│   └── folotoy-ai-passport/    # ESP-IDF 组件与示例工程 (ESP32-C3 0-PSRAM + ES8311 + CW2017 + ST7789P3)
├── adapters/                   # 外部硬件适配层 (Plaud SDK 开源协议抽象 & WatchFolderService)
├── backend/                    # FastAPI + Bonjour + 可插拔 ASR + 设备注册 + 多端导出
├── mac-app/                    # Echooooo 原生 SwiftUI + AppKit Mac 工作台
├── ios/                        # [Optional Companion App] iPhone 原生 SwiftUI 工程 (0 付费 Capability)
├── scripts/                    # simulate_hardware.py 硬件端到端模拟器
├── shortcuts/                  # iOS 快捷指令分享菜单入库指南
├── docs/                       # ARCHITECTURE.md / API_CONTRACT.md / ESP32_HARDWARE.md / FOLOTOY_AI_PASSPORT.md / PLAUD_ADAPTER.md
├── tests/                      # 后端端到端测试
├── config.example.json         # 配置文件模板
└── LICENSE                     # MIT 开源协议
```

---

## 开源协议与第三方 SDK 边界声明

本项目基于 [**MIT License**](LICENSE) 开源。为严格遵守第三方厂商许可协议，闭源商业 SDK 二进制包（如 Plaud Partner `.framework` / `.xcframework` / `.aar`）**不包含在本仓库中**；仓库仅提供开源协议接口与配置模板，详见 [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md)。
