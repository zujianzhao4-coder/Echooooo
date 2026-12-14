# Plaud & 第三方录音硬件双轨接入指南

Echooooo 为 Plaud Note / NotePin 及各类便携录音设备提供 **Track A（官方合作 SDK / API 集成）** 与 **Track B（零资质 Watch Folder 即插即用）** 两条完整接入路径。

---

## Track A：官方 `Plaud-AI/plaud-sdk-public` 合作伙伴接入（规范架构）

### 1. 为什么闭源二进制不进入 MIT 仓库？

Echooooo 主仓库采用 **MIT 开源协议**。Plaud 官方移动端 SDK（`Plaud-AI/plaud-sdk-public` 中的闭源 `.framework` / `.xcframework` / `.aar` 二进制包）受其厂商商业许可与分发条款约束，**不得直接提交至开源代码库**。

因此，Echooooo 在 [`adapters/plaud/`](../adapters/plaud/) 中提供干净的开源协议抽象与安全配置模板，二进制依赖完全由开发者/合作方在本地按官方流程引入：

| 文件 | 作用 |
|---|---|
| `adapters/plaud/HardwareCaptureAdapter.swift` | 开源 Swift 协议抽象（`HardwareCaptureAdapter`、`HardwareDeviceDescriptor`、`HardwareAudioFile`、`TransferReceipt`） |
| `adapters/plaud/PartnerConfig.xcconfig.example` | Xcode 合作伙伴凭据配置模板（复制为被 `.gitignore` 忽略的 `PartnerConfig.xcconfig`） |
| `adapters/plaud/plaud_bridge.py` | Python 桥接脚本：连接 Echooooo 后端设备注册、Token 代理与整段文件同步 |
| `adapters/plaud/README.md` | 合作 SDK 本地链接、Xcode Build Settings 与签名隔离说明 |

> 仓库 `.gitignore` 已显式屏蔽 `PartnerConfig.xcconfig`、`*.framework`、`*.xcframework`、`*.aar`，防止误提交闭源二进制或合作凭据。

### 2. 服务端 Partner Token 安全代理

为避免移动端或桌面端直接硬编码 Plaud Developer Secret，Echooooo 后端提供凭据代理接口 `POST /api/integrations/plaud/token`：

1. 在 `~/.config/echooooo/config.json`（兼容旧版 `~/.config/echobean/config.json`，或通过 `POST /api/config`）填入：
   - `plaud_client_id`
   - `plaud_api_key`（`GET /api/config` 会自动脱敏为 `"***"`）
   - `plaud_api_base`（默认 `"https://platform.plaud.cn/api"`）
2. 客户端调用 `POST /api/integrations/plaud/token`（可传空 `{}` 复用服务端持久化配置）：
   - **未配置时**：返回 HTTP `200` 及引导 JSON：
     ```json
     {
       "ok": false,
       "configured": false,
       "error": "...",
       "setup_guide": "docs/PLAUD_ADAPTER.md",
       "hint": "..."
     }
     ```
   - **已配置且上游鉴权成功时**：返回 `{"ok": true, "configured": true, "access_token": "...", "expires_in": 3600}`。

### 3. 整段文件同步与 `safe_to_delete` 安全擦除协议

硬件录音设备容量有限，Echooooo 严格要求 **落盘 + 幂等校验完成后才允许硬件删文件**：

1. 适配器通过 `POST /api/devices/register` 上报设备（`vendor="plaud"`、电量、剩余存储）。
2. 将设备录音文件上传至 `POST /api/ingest/file?sync=1`（表单字段：`file`、`hardware_file_id`、`device_id`、`vendor=plaud`、`device_name`、`recorded_at`、`capture_mode=ambient|call`、`is_highlight`、`highlight_note`）。
3. 后端完成落盘、`hardware_file_id` 去重索引与任务入库（`sync=1` 时等待转录完成），返回：
   ```json
   {
     "ok": true,
     "segment_id": "audio_abc123def456",
     "task_id": "audio_abc123def456",
     "hardware_file_id": "plaud_20261214_001",
     "duplicate": false,
     "status": "done",
     "capture_mode": "call",
     "safe_to_delete": true,
     "transcript": "...",
     "error": null
   }
   ```
4. 仅当响应满足 `ok == true && safe_to_delete == true` 时，适配器才可返回 `TransferReceipt` 并通知硬件清理本地缓存。同一 `hardware_file_id` 重试时直接返回 `duplicate: true` 与 `safe_to_delete: true`，绝不重复转录或误删。

---

## Track B：零资质极速个人方案（Mac Watch Folder）

如果你暂时没有 Plaud 官方开发者资质，或者使用任意 **USB 录音笔 / 飞书/讯飞录音文件导出 / 手机网盘自动同步音频目录**，可直接使用 Echooooo 内置的 **Watch Folder 自动监听服务**（[`adapters/watch_folder/watcher.py`](../adapters/watch_folder/watcher.py) `WatchFolderService`），**零配置门槛、即时生效**：

### 使用步骤

1. **准备同步目录**：将 Plaud Desktop 导出文件夹、USB 录音笔挂载目录或 iCloud/Dropbox 音频文件夹路径加入监控列表。
2. **配置 Watch Folder**（通过 Mac App「设备」/「设置」页或直接调用 API）：
   ```bash
   curl -X PUT http://127.0.0.1:8765/api/watch-folder/config \
     -H "Content-Type: application/json" \
     -d '{
       "enabled": true,
       "folders": ["~/Documents/PlaudExports", "/Volumes/RECORDER/RECORD"],
       "poll_sec": 5
     }'
   ```
3. **自动识别与 SHA-256 幂等去重**：
   - 后台轮询服务按 `poll_sec`（范围 `2..300` 秒）扫描目标目录中的 `.m4a` / `.wav` / `.mp3` / `.aac` / `.ogg` / `.flac` / `.opus` / `.caf` / `.aiff` 文件，并跳过未写完（文件大小仍在变化）的临时文件。
   - 每个文件基于 **文件内容 SHA-256** 生成唯一幂等键：同一文件无论重命名、移动或重复扫描，**绝不重复转录**。
   - 如需立即触发一次扫描，可调用 `POST /api/watch-folder/scan`（传 `{"sync": true}` 可同步等待转录完成）。

### 一键端到端模拟验证

无需实体硬件即可验证整套 Plaud 与 Watch Folder 流水线：

```bash
python3 scripts/simulate_hardware.py --mode plaud
python3 scripts/simulate_hardware.py --mode watch_folder
```
