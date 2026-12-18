# Echooooo 全平台上线与分发工程总案（iPhone + Apple Watch + macOS）

> 适用版本：**v1.6.0+**（统一版本真相源见根目录 `VERSION`）
> 覆盖轨道：**轨道 A（商业正式上线：$99/年 Apple Developer Program）** 与 **轨道 B（$0 零付费账号即时可用）**

---

## 1. 全平台分发决策树（一目了然）

```text
Echooooo 发布目标
├── iPhone + Apple Watch
│   ├── [$99 商业正式上线（强烈推荐）]
│   │   └── Xcode Archive (Release) → TestFlight 内测/公测 → App Store 正式上架
│   │       • iPhone 与 Watch 打包在同一 App Bundle，用户 App Store 一键安装，Watch 自动伴随安装
│   │       • 零 7 天续签限制、无 3 App ID 上限、支持 App Groups / Share Extension / 后台蓝牙恢复
│   └── [$0 零付费账号即时体验]
│       ├── 仅 iPhone（推荐 SideStore / AltStore / Sideloadly）
│       │   └── 使用 CI 生成的 `Echooooo-iOS-SideStore-unsigned.ipa`（已剥离 Watch 与 PlugIns 扩展，仅占 1 个免费 App ID）
│       └── iPhone + Apple Watch + iOS 小组件完整三端体验
│           └── 使用 Xcode USB 直连编译签名（或 TrollStore 安装 `Echooooo-iOS-Watch-unsigned.ipa`）
│               ⚠ 注意：免费 Apple ID 每 7 天硬性上限为 **3 个活跃 App ID** 且不支持付费 `App Groups` Capability：
│                 • App ID #1：`EchoBean`（iOS 主 App）
│                 • App ID #2：`EchoBeanWatch`（watchOS 独立 App，含 Ultra 2 操作按钮 `AppIntents`，占 0 个额外 App ID）
│                 • App ID #3：`EchoBeanWidget`（iOS 桌面小/中号 + 锁屏 + iOS 18+ 控制中心小组件，通过 `echobean://` 与 `AppIntents` 无感运行，零付费 Entitlements）
│                 • 恰好 `3 / 3` 满额达标；切勿在免费签名中强行加入第 4 个独立 watchOS WidgetKit 扩展，否则会触发 Apple 3-App-ID 上限导致真机签装失败！
└── macOS (`Echooooo.app`)
    ├── [路线 A：官网 / GitHub Direct Distribution（强烈推荐）]
    │   └── Developer ID Application 内向外签名 + Hardened Runtime + `notarytool` 苹果公证 + Stapling
    │       + 原生 EchoUpdater (Ed25519 签名 OTA) + 自包含 DMG + 本地 Homebrew Cask 配方
    │       • 完整保留本地 Python/ASR 守护进程、USB 串口烧录/配网、全局音频与任意 Obsidian Vault 读写能力
    │       • 用户双击 DMG 拖入 Applications 零 Gatekeeper 警告，真正「开箱即用」
    ├── [路线 B：Mac App Store（受限备选）]
    │   └── 强制 App Sandbox：禁用任意路径 Obsidian 读写（需逐目录 Security-Scoped Bookmark）、禁用 `/usr/sbin/lsof` 与 USB-CDC 串口自由访问、嵌入式 PyInstaller 审校成本极高（仅建议未来纯 Swift 轻量客户端考虑）
    └── [$0 阶段本地/开源尝鲜]
        └── Ad-Hoc 签名 DMG（`bash mac-app/build_dmg.sh`）+ 首次打开右键打开或解除隔离说明
```

---

## 2. 统一版本管理与上线前自动化自检

仓库已建立单一版本真相源与自动防呆脚本，严禁手动散改各处版本号或在 `dist/` 堆砌平行副本：

```bash
# 1. 修改根目录 VERSION 后，一键同步至后端、Mac、iOS、Watch、Web Flasher
python3 scripts/sync_version.py

# 2. 执行全平台上线合规校验（版本一致性、AppIcon 尺寸/不透明通道、PrivacyInfo.xcprivacy、Info.plist、隐私泄露扫描）
python3 scripts/verify_release_readiness.py
```

---

## 3. 商业正式上线轨（$99/年 Apple Developer Program）全套操作手册

### 3.1 账号与基础资产准备（一次性，约 30 分钟）

1. **开通 Apple Developer Program**（个人或公司账号，$99/年）。
2. **注册 Bundle IDs**（Apple Developer Portal → Certificates, Identifiers & Profiles）：
   - iOS App：`com.echobean.ios`（付费账号可勾选 App Groups `group.com.echobean.shared`，实时激活 `SharedWidgetSnapshotStore` 今日统计同步；免费账号保持空 Entitlements 即可优雅降级）
   - watchOS App：`com.echobean.ios.watchkitapp`（如付费账号希望增加独立表盘复杂功能，可再新增第 4 个 App ID `com.echobean.ios.watchkitapp.widget`）
   - iOS WidgetKit Extension：`com.echobean.ios.widget`（含主屏小/中号 + 锁屏 + iOS 18+ 控制中心控件；付费账号可与主 App 共用 App Groups `group.com.echobean.shared`）
   - macOS Direct Distribution：`com.echobean.mac`
3. **申请证书**：
   - iOS / Watch / Widget：**Apple Distribution** 证书 + 3 份 App Store Provisioning Profiles（`IOS_PROVISION_PROFILE_BASE64`、`WATCH_PROVISION_PROFILE_BASE64`、`WIDGET_PROVISION_PROFILE_BASE64`，在 CI 中自动映射到 `com.echobean.ios` / `.watchkitapp` / `.widget`）
   - macOS Direct：**Developer ID Application** 证书（用于签名 `.app` 与 `.dmg`）
4. **创建 App Store Connect API Key**（Users and Access → Integrations → App Store Connect API）：
   - 下载 `.p8` 私钥，记录 `Key ID` 与 `Issuer ID`（用于 CI 全自动上传 TestFlight 与 `notarytool` 公证）。
5. **公开隐私政策与支持页面**：
   - 仓库已内置 [`docs/PRIVACY.md`](./PRIVACY.md)，开启 GitHub Pages 后即可作为 App Store Connect 的 Privacy Policy URL 与 Support URL。

### 3.2 iPhone + Apple Watch 上架合规清单（已内置至代码库）

| 合规检查项 | Apple 审核规则 / 错误码 | 仓库内状态与文件 |
|---|---|---|
| **1024×1024 无透明通道图标** | ITMS-90022 / ITMS-90704 | 已生成不透明全出血 RGB PNG：`ios/EchoBean/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png` 与 `ios/EchoBeanWatch/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png` |
| **隐私清单 (`PrivacyInfo.xcprivacy`)** | ITMS-91053（Required Reason APIs） | 已内置三端清单，完整声明 `UserDefaults (CA92.1)`、`SystemBootTime (35F9.1)`、`FileTimestamp (C617.1)`，`NSPrivacyTracking = false` |
| **出口合规加密声明** | Export Compliance 审核阻塞 | iOS / Watch / macOS `Info.plist` 均已声明 `ITSAppUsesNonExemptEncryption = false` |
| **ATS 网络传输安全** | ATS Review 警告 | iOS `Info.plist` 已移除冗余 `NSAllowsArbitraryLoads`，仅保留 `NSAllowsLocalNetworking = true`（兼容 `.local`/局域网 IP/Tailscale） |
| **权限用途说明（双语）** | Guideline 5.1.1 | `NSMicrophoneUsageDescription`、`NSLocalNetworkUsageDescription` + `NSBonjourServices (_echobean._tcp)`、`NSCameraUsageDescription`、`NSBluetoothAlwaysUsageDescription` 齐全 |
| **后台模式合规** | Guideline 2.5.4 (`audio`, `bluetooth-central`) | iOS 录音与蓝牙硬件断线续传均实现了 `CBCentralManagerOptionRestoreIdentifierKey`；Watch 支持独立离线录音（`WKRunsIndependentlyOfCompanionApp = true`）与音频中断恢复 |
| **版本号动态注入** | 避免 Archive 版本错位 | iOS/Watch `Info.plist` 已统一改为 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` |

#### App Store 审核演示与 Review Notes 模板（直接粘贴至 App Store Connect）

> **Review Notes（建议直接复用）**：
> 1. **Standalone Functionality (Guideline 4.2)**: Echooooo works completely standalone on iPhone and Apple Watch without requiring any external hardware or desktop server. Reviewers can immediately record voice notes, paste video/article links into the top quick-capture bar, mark highlights, and browse history offline.
> 2. **Background Audio (`audio`)**: Used strictly while the user has actively started a voice recording session on iPhone or Apple Watch so meetings and lectures continue recording when the screen locks. A visible recording indicator and Stop button are always shown.
> 3. **Background Bluetooth (`bluetooth-central`)**: Optional companion feature for open-source ESP32 / wearable voice hardware over BLE (`CBCentralManager` state restoration) to receive offline recorded audio packets cleanly. No hardware is required to evaluate core app functionality.
> 4. **Local Network & Bonjour (`_echobean._tcp`)**: Optional LAN sync with the user's own macOS Echooooo desktop companion for local-first transcription. No cloud account is required.
> 5. **Demo Video**: 随审核附带 45 秒录屏，演示：① 独立离线录音与锁屏保持；② 粘贴公开视频链接收录；③ Apple Watch 独立抬腕录音+高光打标并同步至 iPhone。

#### iOS + Watch 打包与上传命令（本地或 GitHub Actions）

```bash
# 本地配置 Signing（复制模板并填入 TEAM_ID，该文件已被 .gitignore 忽略）
cp ios/Config/Signing.xcconfig.example ios/Config/Signing.xcconfig

# 1. Archive（同时包含 EchoBean iOS + EchoBeanWatch）
xcodebuild archive \
  -project ios/EchoBean.xcodeproj \
  -scheme EchoBean \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -xcconfig ios/Config/Signing.xcconfig \
  -archivePath build/Echooooo.xcarchive

# 2. Export & Upload 至 TestFlight / App Store Connect
xcodebuild -exportArchive \
  -archivePath build/Echooooo.xcarchive \
  -exportPath build/export \
  -exportOptionsPlist ios/ExportOptions-AppStore.plist
```

---

### 3.3 macOS Direct Distribution 上线闭环（Developer ID + 公证 + 原生 EchoUpdater OTA）

#### 为什么首选 Direct Distribution（路线 A）？
macOS 版 `Echooooo.app` 内置本地离线 ASR/视频解析守护进程（`backend-runtime`）、USB 串口硬件配网（`/dev/cu.*`）、Bonjour 局域网广播及用户自选 Obsidian Vault 自由读写。走 **Developer ID 公证直发** 可让用户双击即用、无需繁琐沙盒授权弹窗，并天然兼容 Homebrew 与自动更新。

#### 本地一键签名 + 苹果公证流程

```bash
# 0. 首次在钥匙串保存 notarytool 凭证（仅执行一次）
xcrun notarytool store-credentials "EchoooooNotary" \
  --apple-id "<your-apple-id>" \
  --team-id "<YOUR_TEAM_ID>" \
  --password "<app-specific-password>"

# 1. 构建自包含 Python/ASR 运行时（含 yt_dlp 模块与 ffmpeg 强校验）
bash mac-app/build_runtime.sh

# 2. 内向外签名 Echooooo.app（自动对 backend-runtime 内全部 80+ Mach-O 二进制开启 Hardened Runtime + Timestamp）
bash mac-app/build_app.sh \
  --sign-identity "Developer ID Application: Your Name (YOUR_TEAM_ID)"

# 3. 打包 DMG、签名、提交 Apple 公证并 Staple 票据
bash mac-app/build_dmg.sh \
  --sign-identity "Developer ID Application: Your Name (YOUR_TEAM_ID)" \
  --notary-profile "EchoooooNotary"

# 4. 终极 Gatekeeper 验真（必须输出 accepted）
spctl -a -vv -t open --context context:primary-signature dist/Echooooo-macOS-arm64.dmg
```

#### 自动更新与包管理接入
- **Homebrew Cask**：仓库已提供标准配方 [`packaging/homebrew/echooooo.rb`](../packaging/homebrew/echooooo.rb)（标注 `depends_on arch: :arm64`），发布公证 DMG 后填入 SHA-256 推送至个人 Homebrew tap 后即可用 `brew install --cask` 安装与升级。
- **内置 Ed25519 签名 OTA 自动更新（`EchoUpdater`）**：已内置纯 Swift OTA 引擎（`mac-app/EchoBeanMac/Sources/EchoUpdater`），通过 `scripts/release_mac_update.py` 生成 Ed25519 签名的 `latest-mac.json` 与 `appcast.xml`，无第三方框架或 XPC 签名冲突；详细操作见 [`docs/MAC_AUTO_UPDATE_RELEASE_GUIDE.md`](./MAC_AUTO_UPDATE_RELEASE_GUIDE.md)。

#### 路线 B：Mac App Store 沙盒裁剪对照（仅备查）
若未来发布纯轻量化 Mac App Store 版本，必须执行以下裁剪：
1. 开启 `com.apple.security.app-sandbox = true`；
2. 移除 `lsof`/`networksetup`/`/dev/cu.*` 串口直连（改用仅 BLE + 局域网发现）；
3. Obsidian Vault 读写改为 `NSOpenPanel` + Security-Scoped Bookmarks 持久化；
4. 将本地后端转为独立 XPC Service 或内嵌纯 Swift/CoreML ASR（WhisperKit / SenseVoice CoreML）替代 PyInstaller。

---

## 4. $0 零付费账号即时分发轨（开箱即用零折腾）

在尚未开通 $99 Apple Developer 账号前，仓库 CI 已自动保障零成本可用闭环：

1. **iPhone（SideStore / AltStore 推荐）**：
   - GitHub Actions `build-ios-ipa.yml` 自动产出两份独立包：
     - **`Echooooo-iOS-SideStore-unsigned.ipa`**（iPhone 精简版，已移除 `Watch/` 与 `PlugIns/`，仅消耗 **1 个免费 App ID**，SideStore / AltStore / Sideloadly 安装成功率 100%）。
     - **`Echooooo-iOS-Watch-unsigned.ipa`**（完整版含 Apple Watch + iPhone 小组件，供 TrollStore 或有付费证书的用户重签使用）。
   - 配套 [`docs/sidestore-source.json`](./sidestore-source.json) 仓库源清单，用户添加进 SideStore 即可自动获取更新。
2. **iPhone + Apple Watch Ultra 2 + iOS 原生小组件（$0 实机 3/3 App ID 边界）**：
   - 免费个人 Apple ID 的 7 天上限严格为 **3 个 App ID**，不支持付费 `App Groups`：
     - 复制 `ios/Config/Signing.xcconfig.example` 为临时或本地 `Signing.xcconfig`（gitignored），设置 `DEVELOPMENT_TEAM` 与一行 `ECHO_IOS_BUNDLE_ID = com.yourname.echobean`，Xcode 自动派生全部 3 个目标（`EchoBean` + `.watchkitapp` + `.widget`），绝不污染仓库默认 `com.echobean.ios`。
     - Apple Watch Ultra 2 的橙色操作按钮（Action Button）与 Siri 快捷录音/标高光通过 `EchoBeanWatch` 内置 `WatchAppIntents.swift` 实现，**消耗 0 个额外 App ID**；若日后升级为 $99 付费账号，可在 `ios/project.yml` 开启 App Groups（`group.com.echobean.shared`，代码层 `SharedWidgetSnapshotStore` 已内置无感自动探测）并按需增设第 4 个独立 watchOS 表盘 WidgetKit 扩展。
3. **macOS（$0 本地/直发）**：
   - 运行 `bash mac-app/build_dmg.sh` 生成单一最新版 `dist/Echooooo-macOS-arm64.dmg`（Ad-Hoc 签名），用户首次打开时在系统设置「隐私与安全性」点「仍要打开」即可。
4. **iOS 快捷指令一键分享视频链接**：
   - 详见已修正 URL 编码步骤的 [`shortcuts/EchoBean_Share_Guide.md`](../shortcuts/EchoBean_Share_Guide.md)，确保抖音/B站/YouTube/小红书带参数和中文文案的分享链接 100% 完整传入 Echooooo。

---

## 5. GitHub Actions Secrets 配置清单（开通 $99 后填入即全自动）

| 平台 | GitHub Secret 名称 | 用途 |
|---|---|---|
| **macOS** | `MACOS_CERT_P12_BASE64` / `MACOS_CERT_PASSWORD` | Developer ID Application `.p12` 证书 |
| **macOS** | `MACOS_SIGN_IDENTITY` | 签名主体名称，如 `Developer ID Application: ...` |
| **macOS** | `APPLE_ID` / `APPLE_TEAM_ID` / `APPLE_APP_SPECIFIC_PASSWORD` | `xcrun notarytool` 自动公证与 Staple |
| **iOS/Watch** | `IOS_DIST_CERT_P12_BASE64` / `IOS_DIST_CERT_PASSWORD` | Apple Distribution `.p12` 证书 |
| **iOS/Watch** | `IOS_PROVISION_PROFILE_BASE64` / `WATCH_PROVISION_PROFILE_BASE64` | iOS 与 watchOS App Store 描述文件 |
| **iOS/Watch** | `ASC_KEY_ID` / `ASC_ISSUER_ID` / `ASC_KEY_P8_BASE64` | App Store Connect API 自动推送 TestFlight |

> 未配置上述 Secrets 时，所有工作流会自动安全降级至 **$0 无签名/Ad-Hoc 模式**，绝不阻塞日常 CI 与开源构建。
