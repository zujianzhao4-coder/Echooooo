# Echooooo macOS 应用内推送更新（OTA）发布与运维指南

> 架构：**原生 Swift 6 `CryptoKit` Ed25519 + 多镜像容灾下载 + 离线签名校验 + 独立原子替换器**
> 兼容性：同时支持 `$0` Ad-Hoc 本地构建、`Apple Development` 个人签名，以及未来的 `$99` `Developer ID Application` + 苹果公证版本，零 XPC / Sparkle 签名冲突。

---

## 1. 安全信任根与密钥管理（一次性配置）

Echooooo macOS 端内置了经过编译期锁定的 32 字节 Ed25519 **公钥**（`mac-app/EchoBeanMac/Sources/EchoUpdater/UpdateTrustAnchor.swift`），所有更新清单（`latest-mac.json`）与安装包（`Echooooo-macOS-arm64.zip`）在解析或解压前均强制执行离线签名验证（Fail-Closed）。

### 初始化或同步本地签名密钥
```bash
python3 scripts/release_mac_update.py --init-keys
```
- 私钥严格存储在仓库外部：`~/.config/echobean/release_ed25519.key`（权限 `0600`），**严禁提交到 Git 仓库或打印到终端日志**。
- 公钥会自动写入 `UpdateTrustAnchor.swift` 并同步注入打包产物 `Contents/Info.plist`（`EchoUpdatePublicKey`）。
- 建议将 `~/.config/echobean/release_ed25519.key` 妥善备份至密码管理器（如 1Password / iCloud 钥匙串安全笔记）。

### 配置 GitHub Actions 发布密钥（仅需 1 个 Secret）
在仓库 **Settings → Secrets and variables → Actions → Repository secrets** 新增：

| Secret 名称 | 内容 | 说明 |
|---|---|---|
| `ECHO_UPDATE_ED25519_PRIVATE_KEY` | `~/.config/echobean/release_ed25519.key` 的完整 PKCS#8 PEM 文本 | 用于 CI 在打 `v*` 标签时自动签发 `latest-mac.json.sig` 与 `Echooooo-macOS-arm64.zip` 的 Ed25519 签名 |

> 可选：如需为国内用户附带加速镜像，可在 **Actions → Variables** 配置 `ECHO_UPDATE_MIRROR_BASE_URL`（如 `https://cdn.example.com/echooooo/v1.6.1`，多个镜像用英文逗号分隔）。

---

## 2. 一键构建、签名与发布新版本

### 方式 A：推送 Git Tag 全自动发布（推荐）
```bash
# 1. 更新根目录 VERSION 并同步多端版本号
echo "1.6.1" > VERSION
python3 scripts/sync_version.py

# 2. 更新 CHANGELOG.md 后运行上线前合规自检
python3 scripts/verify_release_readiness.py

# 3. 提交并推送版本标签（触发 .github/workflows/release-macos.yml）
git commit -am "release: v1.6.1"
git tag v1.6.1
git push origin main --tags
```
GitHub Actions 会自动构建自包含 `Echooooo.app`、打包 `.dmg` 与 `.zip`、签发 `latest-mac.json` / `latest-mac.json.sig` / `appcast.xml` / `SHA256SUMS.txt` 并挂载至 GitHub Release；所有已安装 Mac 客户端在静默检查后即可一键无感升级。

### 方式 B：本机一条命令构建并签名验证
```bash
# 构建规范 dist/Echooooo.app、DMG、ZIP 与签名清单，并立即全量校验
python3 scripts/release_mac_update.py --build --verify \
  --release-title "Echooooo v1.6.1 体验升级" \
  --highlight "新增应用内一键平滑更新与录音保护机制" \
  --highlight "优化本地转写与知识库导出速度"

# 预演 GitHub Release 上传计划（不产生网络变更）
python3 scripts/release_mac_update.py --publish-github --dry-run

# 确认无误后正式发布至 GitHub Releases
python3 scripts/release_mac_update.py --publish-github
```

---

## 3. 挂载中国区 CDN / R2 / OSS / Vercel 加速镜像

Echooooo 原生支持 **多镜像自动容灾**（连接超时 8s、停滞自动切换下一镜像）：

1. **发布端统一注入镜像**：
   将 `dist/Echooooo-macOS-arm64.zip`、`dist/updates/latest-mac.json`、`dist/updates/latest-mac.json.sig` 同步上传至 Cloudflare R2 / 阿里云 OSS / Vercel 静态桶，构建时附加：
   ```bash
   python3 scripts/release_mac_update.py --build --verify \
     --mirror-base-url "https://r2.example.com/echooooo/v1.6.1"
   ```
2. **用户端或团队自定义源**：
   打开 Echooooo → **设置 → 更新中心 → 高级：自定义更新源 / 镜像地址**，填入镜像的 `https://.../latest-mac.json` 即可立即生效。所有自定义镜像依然强制通过内置 Ed25519 公钥离线校验，镜像篡改会被立刻拦截。

---

## 4. 本地端到端自测流程（无需发布线上 Release）

使用本地 HTTP 回环服务测试完整 OTA 链路（仅当显式开启 `ECHO_UPDATE_ALLOW_LOCALHOST_TEST=1` 时允许 `http://127.0.0.1`，默认正式构建严格仅允许公网 HTTPS）：

```bash
# 终端 1：启动本地更新源
python3 scripts/release_mac_update.py --serve-local --dir dist --port 18888

# 终端 2：以本地测试模式启动应用并在「设置 → 更新中心 → 高级」填入
# http://127.0.0.1:18888/updates/latest-mac.json
ECHO_UPDATE_ALLOW_LOCALHOST_TEST=1 open -n dist/Echooooo.app
```

---

## 5. 更新产物清单说明

每次发布在 `dist/` 下严格保持单版本干净输出，不堆砌平行副本：

| 文件路径 | 用途 |
|---|---|
| `dist/Echooooo.app` | 规范自包含 macOS 应用包 |
| `dist/Echooooo-macOS-arm64.dmg` | 首次下载安装的磁盘映像 |
| `dist/Echooooo-macOS-arm64.zip` | 应用内 OTA 增量式静默下载包（`ditto` 保留权限与软链） |
| `dist/updates/latest-mac.json` | 规范签名更新清单（版本、亮点、多镜像地址、SHA-256 与 Ed25519 签名） |
| `dist/updates/latest-mac.json.sig` | `latest-mac.json` 原始字节的 Ed25519 分离签名（Base64） |
| `dist/updates/appcast.xml` | 兼容 Sparkle 生态的标准 RSS 2.0 Appcast |
| `dist/updates/SHA256SUMS.txt` | 全量发布产物 SHA-256 校验表 |
