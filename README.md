# 录音豆（EchoBean）

> 全天低功耗 iPhone 录音 + 双轨视频收录 + Mac 本地 ¥0 转录 + Obsidian / 云盘 / NotebookLM 知识沉淀套件

---

## 目录结构

```text
echo-bean/
├── docs/API_CONTRACT.md              # iOS / Mac App / Backend 共享接口与 Bonjour 契约
├── docs/ESP32_PROTOCOL.md            # ESP32 硬件录音板 Wi-Fi HTTP / WebSocket / BLE 中继协议
├── ios/                              # iPhone 原生 SwiftUI 工程（0 付费 Capability）
│   ├── EchoBean.xcodeproj            # 可直接 Xcode 打开选 Personal Team Cmd+R 安装
│   ├── project.yml                   # XcodeGen 配置（可选）
│   ├── EchoBean/                     # SwiftUI UI、AVAudioEngine VAD 录音、Bonjour 自动同步、QR 扫码
│   └── EchoBeanCore/                 # 纯 Swift 核心包（VADDetector / URLSchemeParser / SyncQueueStore + 单测）
├── shortcuts/                        # iOS 快捷指令（分享菜单“存入录音豆”）配置指南与配方
├── backend/                          # FastAPI + Bonjour + 可插拔 ASR (transcriber.py) + ESP32 接入 + 多端导出
├── mac-app/                          # 原生 SwiftUI + AppKit 伴侣端工程（打包生成 dist/录音豆.app）
├── tests/                            # 端到端测试（真实中文语音 / ESP32 PCM16 / 云端 ASR / 知识库落盘）
├── config.example.json               # 本地配置文件模板（复制至 ~/.config/echobean/config.json 可选定制）
├── LICENSE                           # MIT 开源协议
└── dist/录音豆.app                    # 本地构建产物（已忽略出库，并在 ~/Applications/ 建替身）
```

---

## 1. Mac 伴侣端：`录音豆.app`（直接双击启动）

1. **直接启动**：双击 `dist/录音豆.app` 或 `~/Applications/录音豆.app` 即可启动 Plaud/Apple 风格双栏知识工作台与菜单栏常驻，并自动拉起本地后端（默认 `8765` 端口，若被占用自动切至空闲端口并经 Bonjour `_echobean._tcp` 广播）。
2. **重新打包**：
   ```bash
   bash mac-app/build_app.sh
   ```
3. **可插拔 ¥0 本地 + 低价云端 ASR（`backend/transcriber.py`）**：
   - **本地主力（推荐）**：**阿里 SenseVoiceSmall**（`sherpa-onnx` int8 分段推理，44 分钟实测仅 27.9 秒、RTF 0.0105x、系统热状态保持 `Nominal`，自带中文标点且零幻觉），另有 `mlx-whisper`（`whisper-large-v3-turbo-q4`）与 `whisper-cli` 作为备选。
   - **云端低价切换**：支持在设置页一键切换 OpenAI-Compatible `/audio/transcriptions` 预设（**SiliconFlow `FunAudioLLM/SenseVoiceSmall`** / **Groq `whisper-large-v3-turbo`** / **OpenAI**），填入个人 API Key 即可零发热云端转录（密钥脱敏，绝不入库）。
   - 前置 3 层防幻觉：原生能量/时长静音门限 → `ffmpeg` 人声滤波归一化（`highpass=80,lowpass=7800,dynaudnorm`）→ 字幕幻觉正则过滤。
   - 模型统一缓存于 `~/.cache/echobean/models/`（避开 macOS 桌面目录 TCC 弹窗）。
4. **每日 AI 总结（三级链路 + 测试连接）**：
   - 优先级：`dsh`（DeepSeek Harness `deepseek-v4.1-flash`）→ OpenAI 兼容 DeepSeek API（`~/.config/echobean/config.json` 或环境变量 `DEEPSEEK_API_KEY`）→ `offline-structured` 离线结构化兜底。
   - 设置页提供「测试 DeepSeek 连接」按钮与实时延迟/引擎诊断，日报页面明确标注实际生成引擎。
5. **多端知识库 & 云盘打通**：
   - **Obsidian**：自动写入 `$HOME/Documents/Obsidian Vault/EchoBean/` 下的 `Daily/YYYY-MM-DD.md`、`Clips/`、`Sources/`（含 YAML Frontmatter、标签与 `[[Clips/...]]` 双向链接，单文件严格控制在 100KB 以内）。
   - **Google Drive 双模同步**：自动识别桌面同步盘可写子目录（`~/Library/CloudStorage/GoogleDrive-*/我的云端硬盘` 或 `My Drive`）以及本机 `rclone` 远端（如 `gdrive-main:`），支持在「知识库与同步」面板切换自动双通道 / 桌面盘 / `rclone` 并一键同步到云端 `EchoBean/`；同时支持选择任意自定义本地目录镜像写入。
   - **NotebookLM**：每日/每周高信噪比单文件导出至 `$HOME/Documents/EchoBean/NotebookLM_Sources/`（可自定义），支持一键在 Finder 打开目录并跳转 NotebookLM 网页端导入。

---

## 2. iPhone 原生 App 安装指南（无需 ¥688 付费开发者账号）

本工程严格 **0 付费 Capability**（`ios/EchoBean/EchoBean.entitlements` 为空 `<dict/>`，未启用 iCloud Container、App Groups 或 Push Notifications），避免 Personal Team 签名报错与 3-App-ID 限制。

### 方式 A：Xcode Personal Team 30 秒直装
1. 在已安装 Xcode 的 Mac 上打开 `ios/EchoBean.xcodeproj`（或用 `xcodegen generate` 基于 `ios/project.yml` 重新生成）。
2. 选中 `EchoBean` Target → **Signing & Capabilities**：
   - 勾选 **Automatically manage signing**。
   - **Team** 选择你的个人免费 Apple ID（`Personal Team`）。
   - 若提示 Bundle Identifier 冲突，将 `com.echobean.ios` 改为唯一前缀（如 `com.<yourname>.echobean`）。
3. 数据线连接 iPhone，在 iPhone「设置 → 隐私与安全性」开启开发者模式并信任证书，Xcode 顶部选中真机后按 **`Cmd + R`** 即可运行。

### 方式 B：SideStore / AltStore 突破 7 天过期 + Wi-Fi 自动续签
免费个人账号签名的 App 每 7 天需续签一次，推荐配合 **SideStore**（完全脱离 Mac 数据线，连接家庭 Wi-Fi + WireGuard 本地回环 VPN 即可在手机端自动续签）或 **AltStore**：
1. 在 Mac 用 Xcode Archive / 导出无付费权限 `.ipa`（或直接使用 AltServer / SideServer）。
2. 使用 **SideStore** 导入 `.ipa` 安装后，在 iPhone 快捷指令中创建每周自动化任务「Refresh All Apps」，即可实现全自动 7 天无感续签。

---

## 3. 双轨视频收录（iPhone 快捷指令 Share Sheet）

无需 App Group 或 Share Extension：
1. 在 Mac 打开 `录音豆.app`，于「连接与配对」页面使用 iPhone「录音豆」App 扫码绑定（或同局域网自动 Bonjour 发现）。
2. 按 [`shortcuts/EchoBean_Share_Guide.md`](shortcuts/EchoBean_Share_Guide.md) 在 iPhone「快捷指令」中 3 步创建 **「存入录音豆」** 分享菜单指令（接收分享输入 → URL 编码 → 打开 `echobean://clip?url=...`）。
3. 在抖音、YouTube、B站、小红书刷到高价值内容时点「分享 → 存入录音豆」，Mac 端会自动走 `yt-dlp` 抓字幕（无字幕时仅抽低码率音轨交本地 Whisper 转录），零耗电沉淀为笔记与卡片。

---

## 4. ESP32 硬件录音板预留接入

详见 [`docs/ESP32_PROTOCOL.md`](docs/ESP32_PROTOCOL.md)：
- **HTTP 分片直传** `POST /api/ingest/audio`：原生支持 `pcm16`（raw signed 16-bit LE）、`opus`、`wav`、`m4a`，支持 `(session_id, seq)` 幂等防丢与 `X-Device-Token` 鉴权。
- **WebSocket 流式** `WS /ws/ingest/esp32`：支持持续推送二进制音频帧并在服务端自动切片入库转录。

---

## 5. 本地测试与验收命令

```bash
# 1. iOS 核心包单测（VAD / URL Scheme / 离线队列）
swift test --package-path ios/EchoBeanCore

# 2. 后端端到端测试（真实中文语音合成 -> whisper-cli 转录 -> 双轨视频 -> Obsidian & NotebookLM 导出）
~/miniforge3/bin/python -m pytest -v tests/test_backend_e2e.py

# 3. 编译并打包原生 macOS App
bash mac-app/build_app.sh
```
