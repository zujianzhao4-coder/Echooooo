# Echooooo Privacy Policy / 隐私政策

**Effective Date / 生效日期**: 2026-12-18  
**Applies to / 适用范围**: Echooooo for iOS (`com.echobean.ios`), Echooooo for watchOS (`com.echobean.ios.watchkitapp`), Echooooo Widget & Live Activity (`com.echobean.ios.widget`), and Echooooo for macOS (`com.echobean.mac`)

---

## English Version

### 1. Local-First Promise (Zero Developer Data Collection)
Echooooo is an open-source, local-first personal voice memory workbench. **We do not operate cloud servers, user accounts, analytics pipelines, or advertising SDKs.**

- **Tracking**: None (`NSPrivacyTracking = false`). Echooooo never tracks you across apps or websites and does not access the Advertising Identifier (IDFA).
- **Developer Collection**: Zero. Your audio recordings, transcripts, summaries, highlights, clipped links, and Obsidian/Markdown notes stay exclusively on devices you own and control.

### 2. Device Permissions & Why We Request Them
Each permission is requested only for user-initiated features and can be revoked at any time in System Settings:

| Permission | Platforms | Purpose |
| --- | --- | --- |
| **Microphone** | iOS, watchOS, macOS | Capture standalone voice recordings and perform on-device Voice Activity Detection (VAD). Recording only runs when you explicitly start a session. |
| **Local Network & Bonjour (`_echobean._tcp`)** | iOS, macOS | Optionally discover your own Mac running Echooooo on the same Wi-Fi/LAN to sync voice chunks, clips, and summaries privately without cloud intermediaries. |
| **Bluetooth** | iOS, macOS | Optionally discover and transfer live or offline recordings from compatible open-source wearable recorders (e.g., FoloToy AI Passport / ESP32 / Plaud). |
| **Camera** | iOS | Optionally scan the pairing QR code displayed by your own Mac to establish LAN sync credentials. No photos or video are stored. |

### 3. Optional Third-Party Services (BYOK — Bring Your Own Key)
By default, Echooooo runs offline using local on-device transcription (SenseVoiceSmall / Whisper) and local fallback summarization. If **you** explicitly configure an optional third-party API key (for example DeepSeek, OpenAI, SiliconFlow, Groq, or a self-hosted Ollama/LM Studio endpoint) or enable optional Google Drive / Obsidian folder sync:

- Requests are sent **directly from your device** to the provider or folder you configured.
- Echooooo's developers never see, proxy, log, or store your API keys, transcripts, or audio.
- Please review the privacy policy of any external AI or cloud storage provider you choose to configure.

### 4. Required Reason APIs (`PrivacyInfo.xcprivacy`)
All four Apple targets (`EchoBean`, `EchoBeanWatch`, `EchoBeanWidget`, and `EchoBeanMac`) ship verified `PrivacyInfo.xcprivacy` manifests declaring only first-party on-device functionality:
- `UserDefaults` (`CA92.1`): persist local app settings, pairing preferences, and queue state.
- `FileTimestamp` (`C617.1`): display recording timestamps, order daily memories, and detect watch-folder / Obsidian file updates.
- `SystemBootTime` (`35F9.1`, iOS): compute monotonic elapsed durations during active recording sessions.

### 5. Data Storage, Retention & Deletion
All data is stored locally inside your app sandbox, chosen Obsidian Vault, or user data directory. You can delete individual recordings, clear sync queues, or remove all data at any time by deleting the app and your local data folder.

### 6. Open-Source Transparency & Support
Echooooo's full source code is publicly auditable on GitHub:
- **Repository & Support**: <https://github.com/zujianzhao4-coder/Echooooo>
- **Privacy & Security Inquiries**: <https://github.com/zujianzhao4-coder/Echooooo/issues> (or GitHub Security Advisories for sensitive reports)

---

## 中文版（隐私政策）

### 一、本地优先承诺（开发者零数据收集）
Echooooo 是一款开源、本地优先（Local-First）的个人语音与记忆工作台。**我们不运营任何中心化服务器、不要求注册账号、不集成任何第三方统计分析或广告追踪 SDK。**

- **跨应用追踪**：无（`NSPrivacyTracking = false`）。应用绝不追踪您的跨 App 活动，也不访问广告标识符（IDFA）。
- **开发者数据采集**：零。您的全部录音文件、转写文本、AI 摘要、高光标记、收藏链接与 Obsidian 笔记均完全保存在您自己掌控的本地设备中。

### 二、系统权限说明
各项系统权限仅在您主动使用对应功能时请求，您可随时在系统设置中关闭：

| 权限 | 适用平台 | 使用目的 |
| --- | --- | --- |
| **麦克风** | iOS、watchOS、macOS | 独立录制语音备忘录并进行端侧人声活动检测（VAD），仅在您主动开启录音时运行。 |
| **本地网络与 Bonjour (`_echobean._tcp`)** | iOS、macOS | 可选自动发现同一局域网下您自己的 Mac 端 Echooooo，用于私密同步语音片段、视频链接与笔记，无需经过公网云端。 |
| **蓝牙** | iOS、macOS | 可选发现并同步开源穿戴录音硬件（如 FoloToy AI Passport / ESP32 / Plaud）的实时与离线录音。 |
| **相机** | iOS | 可选扫描您 Mac 端显示的配对二维码以快速填入局域网连接信息，绝不保存任何照片或视频。 |

### 三、可选第三方服务（BYOK 自带密钥）
默认情况下，Echooooo 完全支持在本地离线运行（本地 SenseVoiceSmall 语音转写 + 本地结构化提炼回退）。若**您主动配置**了第三方大模型/云端 ASR API Key（如 DeepSeek、OpenAI、SiliconFlow、Groq 或本地 Ollama）或开启了 Google Drive / Obsidian 目录同步：

- 相关网络请求仅在**您的设备与您自行选择的服务商之间直连**；
- Echooooo 开发者绝不会中转、记录、查看或保存您的 API 密钥或任何内容；
- 请查阅并遵循您所选第三方服务商各自的隐私条款。

### 四、Apple 隐私清单声明（`PrivacyInfo.xcprivacy`）
iOS、watchOS、WidgetKit 扩展（`EchoBeanWidget`）与 macOS 四端均内置标准 `PrivacyInfo.xcprivacy` 清单，仅声明应用自身必需的端侧 API：
- `UserDefaults`（`CA92.1`）：保存本地偏好设置、配对信息与离线同步队列状态；
- `FileTimestamp`（`C617.1`）：展示录音时间、按日排序记忆以及检测监控目录与 Obsidian 笔记增量变化；
- `SystemBootTime`（`35F9.1`，仅 iOS）：计算单次录音会话的单调递增时长。

### 五、数据留存与删除
您的所有数据均存放于您设备的本地目录或自选 Obsidian Vault 中。您可随时在应用内删除单条记录，或通过卸载应用与清理本地数据目录彻底删除全部数据。

### 六、开源透明与联系方式
Echooooo 全部源代码均在 GitHub 公开接受审计：
- **开源仓库与技术支持**：<https://github.com/zujianzhao4-coder/Echooooo>
- **隐私与安全反馈**：<https://github.com/zujianzhao4-coder/Echooooo/issues>
