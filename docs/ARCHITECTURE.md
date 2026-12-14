# Echooooo 系统架构设计（Open Hardware + Local AI Knowledge Base）

Echooooo 采用 **端侧采集硬件 + 开放协议适配层 + 本地零成本 AI 流水线 + 多端知识沉淀** 五层解耦架构，实现全天候、低功耗、完全本地掌控的个人声音与视频知识库。

---

## 1. 全链路数据流架构

```mermaid
flowchart LR
    subgraph L1["1. 采集硬件与多端信源"]
        MIC["Mac 原生麦克风 & 音频拖拽 (AVAudioEngine)"]
        ESP["ESP32-S3 / XIAO Sense (I2S / PDM + RMS VAD)"]
        PASS["FoloToy AI Passport (ESP32-C3 0-PSRAM, ADPCM)"]
        OMI["Omi / BLE 可穿戴设备 (Opus GATT Notify)"]
        PLAUD["Plaud Note / NotePin (SDK / 导出文件)"]
        REC["录音笔 / 桌面目录 (Watch Folder)"]
        CLIP["视频链接 / 快捷指令 (echobean://clip)"]
        IOS["iPhone 伴侣端 (可选 AVAudioEngine)"]
    end

    subgraph L2["2. 适配与统一接入层 (FastAPI + Bonjour)"]
        DEV["设备注册与心跳 (/api/devices/*)"]
        INGEST["流式与切片入口 (/api/ingest/audio & /ws/ingest/stream)"]
        FSYNC["整段文件校验与 ACK (/api/ingest/file safe_to_delete)"]
        WATCH["WatchFolderService (SHA-256 幂等扫描)"]
        PBRIDGE["Plaud Bridge & Token Proxy (/api/integrations/plaud/token)"]
        VCLIP["双轨视频提取 (yt-dlp VTT 字幕 / 音频兜底)"]
    end

    subgraph L3["3. 音频净化与可插拔 ASR"]
        NORM["ffmpeg 人声滤波归一化 (80Hz-7800Hz + dynaudnorm)"]
        GATE["3层防幻觉拦截 (能量门限 + 时长过滤 + 幻觉正则)"]
        ASR["SenseVoiceSmall int8 / MLX Whisper / whisper-cli / Cloud API"]
    end

    subgraph L4["4. 知识提炼与持久化存储"]
        DB[("SQLite WAL (~/.local/share/echooooo/)")]
        LLM["DeepSeek 日报总结 (dsh / OpenAI-Compat / Offline 兜底)"]
        OBS["Obsidian Vault (~/Documents/Obsidian Vault/Echooooo)"]
        NLM["NotebookLM (~/Documents/Echooooo/NotebookLM)"]
        GDRV["Google Drive 双模同步 (Desktop + rclone -> Echooooo/)"]
    end

    subgraph L5["5. 原生控制台"]
        MAC["Echooooo.app (SwiftUI 双栏工作台 + 菜单栏)"]
    end

    MIC --> INGEST
    ESP -->|"Wi-Fi HTTP/WS"| DEV
    ESP -->|"pcm16 + seq"| INGEST
    PASS -->|"120ms ADPCM WS"| INGEST
    OMI -->|"BLE 中继"| INGEST
    PLAUD -->|"Track A SDK"| PBRIDGE --> FSYNC
    PLAUD -->|"Track B 导出"| WATCH
    REC --> WATCH
    CLIP --> VCLIP
    IOS --> INGEST

    DEV --> DB
    INGEST --> NORM
    FSYNC --> NORM
    WATCH --> NORM
    NORM --> GATE --> ASR --> DB
    VCLIP -->|"无字幕时"| NORM
    VCLIP -->|"有字幕直出"| DB

    DB --> LLM
    LLM --> OBS
    LLM --> NLM
    OBS --> GDRV
    NLM --> GDRV
    DB <--> MAC
```

---

## 2. 分层设计与核心保证

### Layer 1：硬件采集与多端输入
- **ESP32 & FoloToy 参考固件**（[`firmware/esp32/`](../firmware/esp32/)、[`firmware/folotoy-ai-passport/`](../firmware/folotoy-ai-passport/)）：ESP32-S3 支持 16kHz / 16-bit / mono 持续采集与端侧 int16 RMS 静音门限；FoloToy AI Passport（ESP32-C3 无 PSRAM）通过 120ms 4:1 IMA-ADPCM 微帧直推降低内存占用至 `< 40 KB`，按键触发高光与即时刷新，断网以 `(session_id, seq)` 指数退避重试不丢片。
- **Plaud & 第三方录音设备**：同时覆盖官方合作 SDK 整段拉取（Track A）与本地文件系统零门槛监听（Track B）。
- **视频剪藏与可选 iPhone App**：`echobean://clip` 接收抖音/B站/小红书/YouTube 链接；`ios/` 为 0 付费 Capability 原生伴侣端。

### Layer 2：幂等接入与设备生命周期
- **三重防重复机制**：
  1. 流式分片以 `(device_type, device_id, session_id, seq)` 合成唯一 `chunk_id`。
  2. 硬件整段同步以 `hardware_file_id` 去重，并在确认落盘后返回 `safe_to_delete: true`，杜绝未入库误删。
  3. Watch Folder 基于文件内容 **SHA-256** 摘要去重，防止重命名或重启重复转录。
- **零配置局域网发现**：通过 macOS 原生 `dns-sd` 广播 `_echobean._tcp` 服务与可选 `X-Device-Token` 局域网鉴权。

### Layer 3：音频净化与本地 ¥0 转录
- 所有外部编码（`pcm16`、`opus`、`adpcm`、`m4a`、`wav` 等）经 `ffmpeg` 统一归一化至 16kHz mono WAV 并执行人声带通滤波。
- 默认主力 **阿里 SenseVoiceSmall**（`sherpa-onnx` int8 量化，模型默认缓存于 `~/.cache/echooooo/models/`，无需 GPU 且低发热，自带标点），并支持 `mlx-whisper`、`whisper-cli`、`faster-whisper` 以及 SiliconFlow / Groq / OpenAI 云端热切换。

### Layer 4：AI 总结与多端知识沉淀
- **配置与本地存储**：配置文件默认位于 `~/.config/echooooo/config.json`，运行库与音频切片位于 `~/.local/share/echooooo/`（向后兼容旧版 `~/.config/echobean/` 与 `~/.local/share/echobean/`）。
- **Obsidian Vault**：默认输出至 `~/Documents/Obsidian Vault/Echooooo`，生成带 YAML Frontmatter 与 `[[Clips/...]]` 双向链接的 `Daily/YYYY-MM-DD.md`、`Clips/`、`Sources/`，严格强制单文件 `< 100KB`。
- **NotebookLM**：默认输出至 `~/Documents/Echooooo/NotebookLM`，导出单文件日报与周期汇总，可直接导入 NotebookLM。
- **Google Drive 双模同步**：自动探测桌面盘挂载目录或 `rclone` 远端同步至云端 `Echooooo/`。
