# Echooooo iOS Companion App (Optional / Sideload Guide)

Echooooo 的核心使用体验围绕 **Mac 桌面端 + 硬件录音设备（FoloToy AI Passport / ESP32 / Plaud）** 构建，iOS 端定位为**可选的轻量配套 App**（适合手机随手录音、剪辑链接投喂与扫码局域网配对）。

> **说明 / Note**：本应用**未上架 App Store**。为了方便开源爱好者自行折腾，GitHub Releases 会同步提供源码构建出的未签名安装包 **`Echooooo-iOS-unsigned.ipa`**（以及对应的 `.sha256` 校验文件），无需付费 Apple Developer 账号即可自签安装。

---

## 零付费能力设计 / Zero Paid Capabilities

`EchoBean`（显示名称 `Echooooo`，最低支持 **iOS 17.0**）刻意保持空 entitlements（`EchoBean/EchoBean.entitlements` 为空字典），**不使用**推送通知、iCloud、App Groups、HealthKit 等需要付费开发者证书的受限能力，仅使用个人免费 Apple ID 即可签名的基础权限：

- **Bonjour 局域网发现**：`_echobean._tcp`（`NSBonjourServices`）+ 本地网络访问（`NSLocalNetworkUsageDescription`），用于自动发现同一局域网内的 Echooooo Mac 端。
- **麦克风与后台音频**：`NSMicrophoneUsageDescription` + `UIBackgroundModes: audio`，用于本地人声活动检测（VAD）并自动剔除静音片段。
- **相机扫码配对**：`NSCameraUsageDescription` + `echobean://` URL Scheme，用于扫描 Mac 端配对二维码快速建立连接。

---

## 方式一：下载 GitHub Releases 未签名 IPA 自签安装

从 [GitHub Releases](../../releases) 下载 `Echooooo-iOS-unsigned.ipa`（建议先核对 `Echooooo-iOS-unsigned.ipa.sha256`），选择任一常见工具自签安装：

1. **AltStore / SideStore**（免费个人 Apple ID）
   - 将 `Echooooo-iOS-unsigned.ipa` 导入 AltStore / SideStore 并使用个人 Apple ID 签名安装；免费账号需每 7 天通过局域网或 Wi-Fi 自动续签一次。
2. **Sideloadly**（Windows / macOS，免费个人 Apple ID）
   - USB 或 Wi-Fi 连接 iPhone，拖入 `Echooooo-iOS-unsigned.ipa`，填入个人 Apple ID 完成签名安装；如遇到 Bundle ID 冲突，可在 Sideloadly 高级选项中修改 Bundle ID（默认 `com.echobean.ios`）。
3. **TrollStore**（仅限兼容系统版本）
   - 若设备已安装 TrollStore，可直接导入 `Echooooo-iOS-unsigned.ipa` 永久安装，无需 7 天续签。

---

## 方式二：使用 Xcode 源码编译安装（个人免费 Apple ID）

```bash
# 1. 如尚未安装 xcodegen，先安装并生成工程
brew install xcodegen
cd ios
xcodegen generate

# 2. 打开 Xcode 工程
open EchoBean.xcodeproj
```

在 Xcode 中：
1. 选中 Target **`EchoBean`** -> **Signing & Capabilities**；
2. **Team** 选择你登录的个人 Apple ID（Personal Team）；
3. 若提示 Bundle Identifier `com.echobean.ios` 已被占用，将其改为你自己独一无二的标识符（例如 `com.<your-handle>.echobean`）；
4. 连接 iPhone 后点击 **Run (`Cmd+R`)**，首次启动前在手机「设置 -> 通用 -> VPN 与设备管理」中信任开发者证书即可。

---

## 本地运行核心模块单元测试 / Core Tests

纯 Swift 逻辑（VAD 检测、URL Scheme 解析、音频会话恢复、离线同步队列）位于 `ios/EchoBeanCore`，可在 macOS 上直接测试：

```bash
swift test --package-path ios/EchoBeanCore
```
