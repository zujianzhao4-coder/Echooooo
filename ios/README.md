# Echooooo iOS & Apple Watch Companion App

Echooooo 移动端由 **iPhone 主应用（`EchoBean`）** 与 **原生 Apple Watch 伴侣应用（`EchoBeanWatch`）** 组成，采用与 macOS 端一致的 **Echooooo Studio Palette**（Midnight Indigo `#141F3D` × Acoustic Teal `#0E8A7E` × Studio Amber `#D97706` × Studio Coral `#E5484D`），并完全符合 **App Store Guideline 4.2 独立可用性要求**。

即使未连接 Mac，iPhone 与 Apple Watch 仍可**100% 独立完成本地 VAD 录音、本地回放、重点打标、外部音频文件导入（Plaud / 语音备忘录 / 文件）**；当回到同一 Wi-Fi / Tailscale 局域网时，所有语音与视频剪藏会自动无感同步至 Mac 端进行本地私密转写与 Obsidian 归档。

---

## 架构概览 / iOS + Apple Watch Architecture

```text
Apple Watch (EchoBeanWatch, watchOS 10+)
  ├─ 抬腕一键录音（16kHz Mono AAC 32kbps，体积小、传输快）
  ├─ 录音中「★ 标重点」+ 触觉反馈（WKInterfaceDevice）
  └─ 离线队列本地持久化 -> WatchConnectivity.transferFile / transferUserInfo
           │
           ▼
iPhone (EchoBean, iOS 17+)
  ├─ WatchRelayManager：自动接收 Watch 录音与重点标记并入队 SyncQueueStore
  ├─ AudioRecorderManager：后台 VAD 静音剔除录音 + 独立本地回放 + 重点标记
  ├─ WearableHubView：零订阅导入 Plaud / 语音备忘录 / Files 音频（.m4a/.mp3/.wav/.opus/.ogg/.flac）
  │   ├─ PlaudHardwareBridgeAdapter（预置 Plaud-AI/plaud-sdk-public 蓝牙/Wi-Fi 接入协议）
  │   └─ FoloToy AI Passport 微信 BLUFI 配网提示
  └─ BonjourSyncManager（_echobean._tcp）：发现局域网 Mac 后静默上传并拉取转写与日报
           │
           ▼
Mac Echooooo -> SenseVoice / MLX Whisper 本地转写 -> Obsidian Daily Note
```

### 目录结构

- `ios/EchoBean/`：iOS 17+ 主应用源码、资源与 `Info.plist`
- `ios/EchoBeanWatch/`：watchOS 10+ 原生独立单 Target SwiftUI 表端源码、资源与 `Info.plist`（支持 Digital Crown 旋转标重点）
- `ios/EchoBeanWidget/`：iOS 17+ 桌面/锁屏小组件、Control Center 控件与灵动岛/锁屏 Live Activity（`EchoRecordingLiveActivity`）
- `ios/EchoBeanCore/`：纯 Swift 核心包（VAD 检测、URL Scheme 解析、Live Activity 共享模型、JSON 离线队列 `SyncQueueStore`）
- `ios/project.yml`：XcodeGen 工程描述文件（同时声明 `EchoBean`、`EchoBeanWatch` 与 `EchoBeanWidget` 三个 Target）

---

## 方式一：XcodeGen 源码构建（推荐 / 支持 iOS + Apple Watch）

```bash
# 1. 如尚未安装 xcodegen，先通过 Homebrew 安装
brew install xcodegen

# 2. 生成包含 EchoBean (iOS) 与 EchoBeanWatch (watchOS) 的 Xcode 工程
cd ios
xcodegen generate

# 3. 打开工程
open EchoBean.xcodeproj
```

在 Xcode 中：
1. 分别选中 Target **`EchoBean`** 与 **`EchoBeanWatch`** -> **Signing & Capabilities**；
2. 将 **Team** 切换为你的 Apple Developer Team；
3. 若默认 Bundle ID 已被占用，请同步修改：
   - `EchoBean`：`com.<your-handle>.echobean`
   - `EchoBeanWatch`：`com.<your-handle>.echobean.watchkitapp`（**必须**以 iOS Bundle ID 为前缀）
   - `ios/EchoBeanWatch/Info.plist` 中的 `WKCompanionAppBundleIdentifier` 同步改为 `com.<your-handle>.echobean`；
4. 选择你的 iPhone（或同时运行 `EchoBeanWatch` Scheme 到 Apple Watch），按 **`Cmd+R`** 运行。

---

## 方式二：集成官方 Plaud 硬件直连 SDK（`Plaud-AI/plaud-sdk-public`）

默认开源仓库**不捆绑任何闭源二进制 Framework**，开箱即可通过应用内「硬件与音频导入」零订阅导入 Plaud App / 语音备忘录 / Files 导出的音频文件（`.m4a/.mp3/.wav/.opus/.ogg/.flac`）。

如果你已申请 Plaud 开发者凭证并希望开启 BLE / Wi-Fi 硬件直连同步：

1. 从官方仓库 [Plaud-AI/plaud-sdk-public](https://github.com/Plaud-AI/plaud-sdk-public) 下载 `PlaudBleSDK.xcframework`（以及可选的 `PlaudWiFiSDK.xcframework`）。
2. 将上述 XCFramework 拖入 Xcode 的 **`EchoBean`** Target -> **General -> Frameworks, Libraries, and Embedded Content**，设置为 **Embed & Sign**。
3. 工程中的 [`WearableHubView.swift`](EchoBean/Sources/WearableHubView.swift) 已通过 `#if canImport(PlaudBleSDK)` 条件编译预留了 `PlaudHardwareBridgeAdapter` 协议与 `PlaudOfficialSDKBridgeAdapter` 骨架：
   - 一旦链接 `PlaudBleSDK.xcframework`，编译器会自动切换至 `PlaudOfficialSDKBridgeAdapter`；
   - 在 `configureSDK(appKey:appSecret:)`、`startDiscovery()`、`connect(to:)`、`fetchRecordingList()`、`downloadRecording(_:destinationDirectory:)` 中对接你的开发者凭证与回调，下载后的音频路径直接调用 `BonjourSyncManager.importAudioFiles(_:sourceLabel:)` 即可无缝进入本地队列与 Mac 转写管线。

---

## 方式三：个人 Apple Developer ($99/年) TestFlight 与 App Store 上架清单

Echooooo 刻意保持**零付费受限 Entitlements**（不使用 Push Notification / iCloud / HealthKit），适合个人独立开发者以最简配置上架 TestFlight 与 App Store：

### 1. 准备 Apple Developer 账号与标识符
- [ ] 注册并激活 **Apple Developer Program**（个人账号 $99/年）。
- [ ] 在 [developer.apple.com](https://developer.apple.com/account/resources/identifiers/list) 创建两个 App ID（或在 Xcode 开启 `Automatically manage signing` 自动注册）：
  - iOS 主应用：`com.<your-domain>.echobean`
  - watchOS 伴侣应用：`com.<your-domain>.echobean.watchkitapp`
- [ ] 核对 `ios/EchoBeanWatch/Info.plist` 中的 `WKCompanionAppBundleIdentifier` 与 iOS 主应用 Bundle ID 完全一致。

### 2. 应用图标与元数据检查
- [ ] 为 `ios/EchoBean/Assets.xcassets/AppIcon.appiconset` 放入 1024×1024 无透明通道 PNG 图标。
- [ ] 为 `ios/EchoBeanWatch/Assets.xcassets/AppIcon.appiconset` 放入 1024×1024 无透明通道 PNG 图标。
- [ ] 核对 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION`（每次上传 TestFlight 需递增 Build 号）。
- [ ] 核对 `ios/EchoBean/Info.plist` 隐私说明（已内置中英双语）：
  - `NSMicrophoneUsageDescription`
  - `NSLocalNetworkUsageDescription` + `NSBonjourServices`（`_echobean._tcp`）
  - `NSCameraUsageDescription`
  - `NSBluetoothAlwaysUsageDescription`
  - `UIBackgroundModes`: `audio`

### 3. 打包上传 TestFlight
1. 在 Xcode 顶部设备栏选择 **Any iOS Device (arm64)**；
2. 菜单栏点击 **Product -> Archive**（会自动连同嵌入式 `EchoBeanWatch.app` 一并归档）；
3. 在 Organizer 窗口点击 **Distribute App -> App Store Connect -> Upload**；
4. 在 App Store Connect 完成「出口合规声明」（仅使用标准系统 HTTPS / 局域网 HTTP，不含自定义加密算法）后，即可邀请自己与测试用户通过 **TestFlight** 安装到 iPhone + Apple Watch（免 7 天重签）。

### 4. App Store 审核（Guideline 4.2 独立性要点）
- [ ] **审核备注（Review Notes）明确说明**：
  > Echooooo is a fully standalone voice memo & audio capture app on iPhone and Apple Watch. Reviewers can immediately record voice memos with automatic silence trimming (VAD), play back recordings locally, mark timestamped highlights, and import existing audio files (.m4a/.mp3/.wav/.flac) from the Files app without pairing a Mac or hardware device. Pairing with a Mac on the same LAN (`_echobean._tcp`) is purely optional for private on-device transcription.
- [ ] 屏幕截图覆盖：iPhone 录音主界面、记录与本地回放详情页、硬件与音频导入中心、Apple Watch 腕上录音页。
- [ ] 隐私营养标签（App Privacy）：选择 **Data Not Collected**（所有音频与数据均仅留在用户本地设备或用户自己的局域网 Mac，无第三方云端追踪或账号体系）。

---

## 方式四：未签名 IPA 自签安装（免付费账号 / 开源折腾）

GitHub Releases 会通过 `.github/workflows/build-ios-ipa.yml` 自动构建两份未签名 IPA（均含 `.sha256` 校验文件）：

1. **`Echooooo-iOS-SideStore-unsigned.ipa`**（推荐 SideStore / AltStore 免费账号）：已剥离 Watch 与 Widget 扩展，仅占 **1 个免费 App ID**。也可在 SideStore 直接添加官方源 `https://raw.githubusercontent.com/zujianzhao4-coder/Echooooo/main/docs/sidestore-source.json`。
2. **`Echooooo-iOS-Watch-unsigned.ipa`**（完整版）：包含 `EchoBeanWatch` 与 `EchoBeanWidget`，适合 TrollStore 或付费证书重签。
3. **Sideloadly / Xcode USB 直连**：如遇 Bundle ID 冲突可在签名设置中改为个人前缀；免费 Apple ID 最多允许 3 个活跃 App ID（`EchoBean` + `EchoBeanWatch` + `EchoBeanWidget` 刚好 3/3）。

---

## 本地运行核心模块单元测试 / Core Tests

纯 Swift 核心逻辑位于 `ios/EchoBeanCore`，可在 macOS 上直接运行单元测试：

```bash
swift test --package-path ios/EchoBeanCore
```
