# Plaud & 第三方随身录音硬件接入指南（¥0 本地 SenseVoice + Obsidian 记忆流水线）

Echooooo 为 **Plaud Note / NotePin**、开源 BLE 拉取工具（`OpenPlod` / `plaude-archiver`）、**Sony / 科大讯飞 USB 录音笔**，以及 **Omi / Friend / OpenGlass** 等开源穿戴设备提供 **4 条完整接入路径**——把你手上现有的录音硬件直接接入本地 **¥0 SenseVoice 转写 + Obsidian 日记 + NotebookLM** 知识库，告别云端按分钟计费！

---

## 路线 0：Mac 端一键 Plaud 官方账号直连 + 蓝牙近场感知（最简首选）

无需自己创建 Developer 应用，也无需手动配置目录：

1. 在 Mac 端「**录音设备 → Plaud 录音卡 / 官方直连**」卡片点击 **「一键连接 Plaud」**，浏览器打开 Plaud 官方登录页完成 OAuth 2.0 PKCE 授权即可自动回传令牌（全本地加密存储，不经任何第三方中转）。
2. 打开即可浏览最近 Plaud 云端录音列表并 **一键导入**（支持直接复用云端转写或保留本地 SenseVoice 重转写）；也可直接在工作台剪藏框粘贴 `https://web.plaud.ai/s/...` 分享链接。
3. 在「蓝牙与导出目录」分页点击 **「扫描附近 Plaud」**，通过 Mac CoreBluetooth 感知周边开启状态的 Plaud Note / NotePin（Service UUID `0x504C` / `0x1910`）。注：新版 Plaud 固件对 BLE 音频流采用与云端配对的会话加密，Mac 端因此统一走 **官方 OAuth 云端拉取 / 本地导出目录（支持 `.qta/.m4a/.mp3`）** 获取无损内容，免去逆向或闭源二进制依赖。
4. 开发者如已申请 Plaud Developer Portal Partner 凭证，可在「Partner SDK」分页或 `POST /api/integrations/plaud/partner-token` 执行官方两步交换（`/developer/api/oauth/partner/access-token` → `/developer/api/open/partner/users/access-token`）。

---

## 路线 1：零代码 Mac Watch Folder（Plaud / Sony / 讯飞 / 任意录音笔首选）

无需任何开发者资质或命令行，Echooooo 后端内置了 [`WatchFolderService`](../adapters/watch_folder/watcher.py)，只要硬件或客户端能导出音频文件到任意文件夹，即可秒变全自动本地转写工作流：

1. **指定同步目录**：
   - **Plaud Note / NotePin**：在 Plaud Desktop / Web 导出目录或 iCloud 同步目录（如 `~/Documents/PlaudExports`）。
   - **Sony / 科大讯飞 / 飞利浦 USB 录音笔**：直接添加挂载盘录音目录（如 `/Volumes/IC RECORDER/REC_FILE` 或 `/Volumes/RECORDER/RECORD`）。
2. **在 Mac `Echooooo.app` 中开启 Watch Folder**（或通过 API 一键配置）：
   ```bash
   curl -X PUT http://127.0.0.1:8765/api/watch-folder/config \
     -H "Content-Type: application/json" \
     -d '{
       "enabled": true,
       "folders": ["~/Documents/PlaudExports", "/Volumes/RECORDER/RECORD"],
       "poll_sec": 5
     }'
   ```
3. **自动稳定检测 + SHA-256 幂等去重**：
   - 自动扫描 `.mp3` / `.m4a` / `.wav` / `.opus` / `.ogg` / `.flac` / `.aac` / `.caf` / `.aiff`，跳过未写完的临时文件（`.tmp` / `.part` / `.crdownload`）。
   - 基于文件内容 **SHA-256** 去重：同一录音重命名、拷贝或反复拔插 USB 录音笔，**绝不重复转写**。
   - 手动立即触发一次扫描：`POST /api/watch-folder/scan`（传 `{"sync": true}` 可同步等待转写结果）。

---

## 路线 2：开源 BLE 本地直拉（`OpenPlod` / `plaude-archiver` → Watch Folder → ¥0 本地转写）

如果你不想经过 Plaud 官方云端或订阅昂贵的 AI 转写额度，可以结合 GitHub 开源蓝牙协议社区工具（如 `OpenPlod` / `plaude-archiver`）直接从 Plaud 硬件把原始音频拉到 Mac 本地目录，再交给 Echooooo 完成本地转写：

```text
[Plaud Note / NotePin]
    │  BLE / USB 本地导出（OpenPlod / plaude-archiver）
    ▼
[~/Documents/OpenPlodDump/*.opus / *.mp3]
    │  Watch Folder 或 scripts/plaud_bridge.py --mode watch
    ▼
[Echooooo 本地后端 :8765/api/ingest/file]
    │  本地 SenseVoice (¥0) + 智能清洗 + Obsidian Daily
    ▼
[你的本地 Obsidian 知识库 + NotebookLM]
```

推荐配合 `scripts/plaud_bridge.py --mode watch` 持续监听多个导出目录（见路线 4）。

---

## 路线 3：官方 Plaud Mobile SDK（`Plaud-AI/plaud-sdk-public`）iOS 集成蓝图

### 为什么闭源二进制不进入 MIT 仓库？

Echooooo 主仓库采用 **MIT 开源协议**。Plaud 官方移动端 SDK（`Plaud-AI/plaud-sdk-public` 提供的 `PlaudBleSDK` / `PlaudWiFiSDK` 闭源 `.framework` / `.xcframework` / `.aar`）受厂商商业许可约束，**不得提交至开源仓库**。

Echooooo 在 [`adapters/plaud/`](../adapters/plaud/) 中提供了干净的开源协议抽象与安全隔离配置（仓库 `.gitignore` 已屏蔽 `PartnerConfig.xcconfig`、`*.framework`、`*.xcframework`、`*.aar`）：

| 文件 | 作用 |
|---|---|
| `adapters/plaud/HardwareCaptureAdapter.swift` | 开源 Swift 协议抽象（`HardwareCaptureAdapter`、`HardwareDeviceDescriptor`、`HardwareAudioFile`、`TransferReceipt`） |
| `adapters/plaud/PartnerConfig.xcconfig.example` | Xcode 合作伙伴凭据配置模板（复制为被忽略的 `PartnerConfig.xcconfig`） |
| `adapters/plaud/plaud_bridge.py` | 轻量 Manifest 同步模块（用于合作方批量回执对接） |
| `adapters/plaud/README.md` | `PlaudBleSDK` / `PlaudWiFiSDK` 本地链接、Xcode Build Settings 与签名隔离说明 |

### 服务端 Partner Token 代理与 `safe_to_delete` 安全擦除协议

1. **凭据零硬编码**：在 `~/.config/echooooo/config.json` 填写 `plaud_client_id`、`plaud_api_key`（`GET /api/config` 自动脱敏为 `"***"`）与 `plaud_api_base`，iOS 端通过 `POST /api/integrations/plaud/token` 获取短期 `access_token`。
2. **设备注册**：适配器调用 `POST /api/devices/register` 上报设备（`vendor="plaud"`、电量、剩余存储）。
3. **幂等上传 + `safe_to_delete` 强校验**：
   - 将 `PlaudBleSDK` / `PlaudWiFiSDK` 拉取的整段文件上传至 `POST /api/ingest/file?sync=1`（表单字段：`file`、`hardware_file_id`、`device_id`、`vendor=plaud`、`device_name`、`recorded_at`、`capture_mode=ambient|call`、`is_highlight`、`highlight_note`）。
   - 仅当后端返回 `{"ok": true, "safe_to_delete": true, ...}` 时，适配器才签发 `TransferReceipt` 并通知硬件清理本地缓存；重复上传同一 `hardware_file_id` 会直接返回 `duplicate: true` 与 `safe_to_delete: true`，绝不重复转写或误删。

---

## 路线 4：极客 CLI 桥接器 `scripts/plaud_bridge.py`（三合一全能桥）

[`scripts/plaud_bridge.py`](../scripts/plaud_bridge.py) 兼容纯 Python 标准库（如已安装 `httpx` 则自动优先使用，否则平滑回退 `urllib`），自带 **SQLite / JSON 双模式 SHA-256 持久化去重状态**，支持 3 种模式：

### 4.1 `--mode watch`：多目录监听（Plaud 导出 / OpenPlod / Sony / 讯飞 USB 录音笔）

```bash
# 先试跑 --dry-run 预览待同步文件（不上传、不写状态）
~/miniforge3/bin/python scripts/plaud_bridge.py \
  --mode watch \
  --dir ~/Documents/PlaudExports \
  --dir /Volumes/RECORDER/RECORD \
  --vendor plaud \
  --dry-run

# 持续后台监听并直推 Echooooo 本地 SenseVoice
~/miniforge3/bin/python scripts/plaud_bridge.py \
  --mode watch \
  --dir ~/Documents/OpenPlodDump \
  --vendor plaud \
  --poll-sec 5

# 索尼 / 讯飞录音笔单次扫描同步（--vendor sony | iflytek | wearable）
~/miniforge3/bin/python scripts/plaud_bridge.py \
  --mode watch \
  --dir /Volumes/IC_RECORDER/REC_FILE \
  --vendor sony \
  --once \
  --sync
```

### 4.2 `--mode plaud-api`：拉取 Plaud 云端原始音频 → 走本地 ¥0 SenseVoice（省掉付费转写时长）

通过环境变量提供你自己的个人 `PLAUD_ACCESS_TOKEN`（脚本绝不硬编码任何凭据），直接把原始录音下载到 Mac 并喂给 Echooooo 本地 SenseVoice + Obsidian 流水线：

```bash
export PLAUD_ACCESS_TOKEN="你的个人_Plaud_Token"
# 可选：自定义区域端点，默认 https://api.plaud.ai
# export PLAUD_API_BASE="https://api.plaud.ai"

# 1) 预览最近 20 条云端录音（不下载、不上传）
~/miniforge3/bin/python scripts/plaud_bridge.py \
  --mode plaud-api \
  --limit 20 \
  --dry-run

# 2) 单次拉取并同步到本地 Echooooo（可选 --save-audio-dir 顺手归档一份原始音频）
~/miniforge3/bin/python scripts/plaud_bridge.py \
  --mode plaud-api \
  --limit 20 \
  --since 2026-01-01 \
  --save-audio-dir ~/Documents/PlaudArchive \
  --once

# 3) 持续定时拉取（每 60 秒轮询一次新增录音，已拉取的 remote_id 自动跳过零下载）
~/miniforge3/bin/python scripts/plaud_bridge.py \
  --mode plaud-api \
  --poll-sec 60
```

### 4.3 `--mode webhook-relay`：穿戴硬件 Webhook 中继（Omi / Friend / OpenGlass / 自定义 ESP32）

启动一个超轻量本地 HTTP 中继服务，自动接收 Omi 实时音频字节流（含原始 PCM16 `?sample_rate=16000` 自动封装 RIFF WAV 头）、`multipart/form-data` 文件上传或 JSON `audio_base64` / `audio_url` 推送，去重后转发至 Echooooo `/api/ingest/file`：

```bash
# 启动中继服务（默认监听 http://127.0.0.1:8789/webhook）
~/miniforge3/bin/python scripts/plaud_bridge.py \
  --mode webhook-relay \
  --bind 127.0.0.1 \
  --port 8789 \
  --vendor omi \
  --relay-token "my-local-relay-secret"
```

支持的推送格式示例：

- **Omi 原始音频字节流 Webhook**：
  `POST http://127.0.0.1:8789/webhook/omi?sample_rate=16000&uid=omi-01`（Body 为 raw PCM16 字节，中继自动封装标准 WAV 头并转发）
- **自定义设备 Multipart 推送**：
  `POST http://127.0.0.1:8789/webhook/wearable`（`file=@clip.m4a`）
- **JSON Base64 推送**（适用于 OpenGlass / 快捷指令 / 自动化脚本）：
  ```bash
  curl -X POST http://127.0.0.1:8789/webhook/openglass \
    -H "Content-Type: application/json" \
    -H "X-Relay-Token: my-local-relay-secret" \
    -d '{"device_id":"glass-01","filename":"idea.mp3","audio_base64":"...","is_highlight":true}'
  ```

---

## 一键模拟与单元测试验证

无需实体硬件即可验证完整流水线与桥接逻辑：

```bash
# 运行 Plaud & Wearable Bridge 完整单元测试
~/miniforge3/bin/python -m pytest -v tests/test_plaud_bridge.py

# 端到端后端模拟验证
~/miniforge3/bin/python scripts/simulate_hardware.py --mode plaud
~/miniforge3/bin/python scripts/simulate_hardware.py --mode watch_folder
```
