# Echooooo iOS 分享菜单一键入库指南

本方案使用系统自带 **「快捷指令（Shortcuts）」+ `echobean://` URL Scheme**，**无需付费苹果开发者账号**、**无需 App Groups / Share Extension**，即可在抖音、YouTube、Bilibili、小红书、Safari 等任意 App 的「分享菜单（Share Sheet）」中一键将视频或网页存入 Echooooo 并同步至 Mac。

---

## 一、快速导入内置 `.shortcut` 文件（推荐）

仓库已预置三个标准的苹果快捷指令工作流文件（均由 `shortcuts/build_shortcuts.py` 可复现生成，默认以**未签名二进制 plist**存放于仓库，避免泄漏个人证书）：

| 文件 | 功能 | URL Scheme / 路径 |
| --- | --- | --- |
| `shortcuts/Echooooo_Clip.shortcut` | 系统共享表单接收任意链接/口令，自动 URL 编码后一键存入 Echooooo | `echobean://clip?url=...` |
| `shortcuts/Echooooo_Highlight.shortcut` | 快速输入备注并触发实时高光打标（适合行动按钮 / 锁屏小组件） | `echobean://highlight?note=...` |
| `shortcuts/Echooooo_VoiceMemo_Inbox.shortcut` | 从苹果「语音备忘录」共享菜单发送录音到 iCloud 收件箱，免全盘权限 | `iCloud Drive/Echooooo Inbox` |

### 导入到 iPhone 的两种方式

1. **Mac 一键本地签名后隔空投送（推荐，10 秒完成）**  
   iOS 15+ 要求导入的 `.shortcut` 文件具备签名；在已登录你个人 Apple ID 的 Mac 上运行以下签名命令（仅对你的个人联系人生效，零外发密钥），然后将生成的 `.shortcut` 隔空投送（AirDrop）到 iPhone 点击「添加快捷指令」即可：
   ```bash
   shortcuts sign --mode people-who-know-me -i shortcuts/Echooooo_Clip.shortcut -o ~/Desktop/Echooooo_Clip.shortcut
   shortcuts sign --mode people-who-know-me -i shortcuts/Echooooo_Highlight.shortcut -o ~/Desktop/Echooooo_Highlight.shortcut
   shortcuts sign --mode people-who-know-me -i shortcuts/Echooooo_VoiceMemo_Inbox.shortcut -o ~/Desktop/Echooooo_VoiceMemo_Inbox.shortcut
   ```
   > 如需公开分发，可先在 Mac「快捷指令」App 中打开上述已签名文件 → 点击共享 → **拷贝 iCloud 链接**，再将你自己的真实 `icloud.com/shortcuts/...` 链接分享给团队或设备使用。
2. **直接使用内置「粘贴」零配置入口**  
   Echooooo iOS 在「录音」与「记录」页均内置原生 `PasteButton`（无系统剪贴板弹窗），复制抖音 / 小红书 / B站 / YouTube 分享文本后轻点一次即可自动识别链接与正文笔记。

---

## 二、纯 iPhone 手动新建「存入 Echooooo」（不依赖 Mac · 仅需 3 步）

1. 打开 iPhone 上的 **「快捷指令」** App，点击右上角 **「+」** 新建快捷指令，命名为 **`存入 Echooooo`**。
2. 点击顶部快捷指令名称下拉菜单 → 打开 **「在共享表单中显示」**（Show in Share Sheet）：
   - 点击 **「接收来自共享表单的：任何内容」**（若仅需接收链接，也可保留默认的「任何内容」，以便同时兼容抖音/小红书携带中文标题的整段分享文本）。
3. 依次添加以下 **3 个操作**：

### 操作布局示意

```text
┌───────────────────────────────────────────────────────────┐
│ 接收来自 [共享表单] 的 [任何内容] 输入                       │
│   如果没有任何输入：请求 [输入]                              │
└───────────────────────────────────────────────────────────┘
                            │
                            ▼
┌───────────────────────────────────────────────────────────┐
│ URL 编码 [快捷指令输入]                                     │
└───────────────────────────────────────────────────────────┘
                            │
                            ▼
┌───────────────────────────────────────────────────────────┐
│ 打开 URL：echobean://clip?url=[URL 编码后的结果]             │
└───────────────────────────────────────────────────────────┘
```

### 操作详细参数（务必按顺序配置，切勿跳过第 1 步「URL 编码」）

> [!IMPORTANT]
> **为什么必须先执行「URL 编码」？**  
> 抖音、小红书、B站、YouTube 的系统分享内容通常包含中文标题、空格、`?`、`&`、`=`、`#` 等特殊字符。如果直接把 `[快捷指令输入]` 拼进 `echobean://clip?url=` 而不先做 URL 编码，iOS 在解析 URL Scheme 时会在第一个 `&` 或 `#` 处截断链接，导致视频无法识别或参数丢失。

1. **网页 / 脚本 → `URL 编码`（URL Encode）**
   - **操作模式**：保持默认 **`编码`（Encode）**（⚠ 切勿误选成「解码 / Decode」）。
   - **输入变量**：点击参数位选择 **`快捷指令输入`（Shortcut Input）**。
   - **作用**：将抖音分享口令、中文标题及 `?`、`&`、`=`、`#`、换行符等全部安全转义为百分号编码，保证 100% 完整传入 Echooooo。
2. **网页 / 脚本 → `打开 URL`（Open URLs）**
   - 在 URL 输入框先手动键入固定前缀：`echobean://clip?url=`
   - 光标紧跟在 `=` 后面（不要加空格），从键盘上方变量栏插入上一步的输出变量 **`URL 编码后的文本`（URL Encoded Text）**。
   - 最终效果应严格形如：`echobean://clip?url=[URL 编码后的文本]`。
   - 若希望每次附带一条自定义备注，需对备注文本**同样先执行一次 `URL 编码`**，再拼接为：
     `echobean://clip?url=[URL 编码后的文本]&note=[备注的 URL 编码结果]`。
3. 点击右上角 **「完成」** 保存。

### 常见排查（30 秒定位）
- **点了共享后 Echooooo 提示「未识别到有效链接」**：检查第 2 步「打开 URL」里插入的变量是否是 **`URL 编码后的文本`**（而不是原始的 `快捷指令输入`），并确认第 1 步模式是 **`编码`** 而非 `解码`。
- **共享菜单里找不到「存入 Echooooo」**：打开快捷指令详情页（点击顶部名称下拉菜单）→ 确认已开启 **「在共享表单中显示」**，且输入类型包含 **「任何内容」**（或至少勾选 `URL`、`文本`、`Safari 浏览器网页`）。
- **不想配置快捷指令也能零弹窗一键粘贴**：Echooooo iOS 在「录音」页提供 **「粘贴链接收内容」**、在「记录」页提供 **「粘贴链接收录」** 入口（基于系统原生 `PasteButton`），复制抖音/B站/YouTube/小红书/小宇宙/播客链接后点一下即可收录，零剪贴板权限弹窗。

---

## 三、日常使用方式

### 方式 1：系统分享菜单（推荐）
1. 在 **YouTube / B站 / 小红书 / 小宇宙 / Safari** 中点击「分享」→「更多」→ 选择 **「存入 Echooooo」**（Safari 网页与文章会自动提取首条链接再编码，避免传入整页 HTML）。
2. 在 **抖音** 中点击「分享」→「分享到 / 更多（系统分享）」→ 选择 **「存入 Echooooo」**；若抖音只提供「复制链接」，直接复制后打开 Echooooo App，在「录音」页的 **「粘贴链接收内容」** 或「记录」页的 **「粘贴链接收录」** 轻点「粘贴」，App 会自动提取 `https://v.douyin.com/...` 链接与文案备注。
3. Echooooo 收到 `echobean://clip?url=...` 后，会自动识别平台来源（`douyin` / `youtube` / `bilibili` / `xiaohongshu` / `x` / `xiaoyuzhou` / `podcast` / `plaud` / `feishu` / `direct_media` / `web`）并静默提交至 Mac 端 `POST /api/clip` 下载转写。

### 方式 2：锁屏 / 灵动岛 / 行动按钮快速高光打标（可选）
你可以再建一个名为 **`Echooooo 高光打标`** 的快捷指令，仅需 1 个操作：
- **打开 URL**：`echobean://highlight?note=`（或配合「听写文本 / 询问输入」传入备注）

可将该快捷指令绑定到 iPhone 行动按钮（Action Button）、锁屏小组件或背面轻点，开会或散步时盲操打标重要灵感。（Apple Watch 请使用手表端内置 AppIntents「Echooooo 腕上标记高光」，无需通过 URL Scheme。）

---

## 四、常见平台链接识别说明

| 平台 | 常见链接形式 | Echooooo 识别 `source_app` |
| --- | --- | --- |
| 抖音 | `https://v.douyin.com/...`、`www.douyin.com/...`（含中文分享文案） | `douyin` |
| YouTube | `https://www.youtube.com/watch?v=...`、`https://youtu.be/...` | `youtube` |
| Bilibili | `https://www.bilibili.com/video/BV...`、`https://b23.tv/...` | `bilibili` |
| 小红书 | `https://www.xiaohongshu.com/...`、`https://xhslink.com/...` | `xiaohongshu` |
| X / Twitter | `https://x.com/...`、`https://twitter.com/...` | `x` |
| 小宇宙播客 | `https://www.xiaoyuzhoufm.com/episode/...` | `xiaoyuzhou` |
| 播客 / RSS | Apple Podcasts / Overcast / Pocket Casts / `*.rss` / `feed.xml` | `podcast` |
| Plaud 分享 | `https://web.plaud.ai/s/...` | `plaud` |
| 飞书 / Lark | `https://*.feishu.cn/minutes/...`、`docx/...`、`wiki/...` | `feishu` |
| 音视频直链 | `.mp3` / `.m4a` / `.wav` / `.mp4` / `.qta` / `.flac` 等直链 | `direct_media` |
| 其他网页 | 任意 `http://` / `https://` 链接 | `web` |

---

## 四之二、iPhone / Apple Watch 免上架直连：系统「语音备忘录」两栖方案

在未通过 App Store 安装手机/手表端前，直接用 Apple 自带 **语音备忘录** 即可：
1. **自动 iCloud 增量同步（全自动，支持 `.qta` / `.m4a`）**：在 Mac 端「录音设备 → Apple 语音备忘录」开启增量监听，iPhone 与 Watch 抬腕录音后自动入库，并优先复用 Apple 原生 `tsrp` 字幕同时保留原音频回放。
2. **快捷指令收件箱（无需全盘隐私权限，任意历史录音一点即传）**：导入 `shortcuts/Echooooo_VoiceMemo_Inbox.shortcut`，在苹果「语音备忘录」任选一条点击「共享 → Echooooo 语音收件箱」即自动存至 `iCloud Drive/Echooooo Inbox` 触发转写。

---

## 五、零付费账号安装提示（$0 轨道）

- **方式 A：SideStore / AltStore 无线安装（仅 iPhone，推荐）**  
  从 GitHub Releases 下载 **`Echooooo-iOS-SideStore-unsigned.ipa`**（已剥离 Apple Watch 目标，仅占用 **1 个免费 App ID**，不会触发个人账号 3 App ID 上限），或直接在 SideStore 中添加仓库源 `https://raw.githubusercontent.com/zujianzhao4-coder/Echooooo/main/docs/sidestore-source.json`。
- **方式 B：Xcode USB 直连安装（同时安装 iPhone + Apple Watch）**
  1. 使用 Mac 上的 Xcode 打开 `ios/EchoBean.xcodeproj`（或复制 `ios/Config/Signing.xcconfig.example` 为 `ios/Config/Signing.xcconfig` 填入个人 Team ID）。
  2. 在左侧导航分别选中 `EchoBean` 与 `EchoBeanWatch` Target → **Signing & Capabilities** → `Team` 选择你的免费个人 Apple ID（Personal Team），`Bundle Identifier` 可改为个人唯一前缀（Watch 须保持 `<iOS_Bundle_ID>.watchkitapp`）。
  3. 工程 `EchoBean.entitlements` 保持空 `<dict/>`，不启用 iCloud / App Groups / Push 等任何付费 Capability，连接 iPhone 按 `Cmd + R` 即可运行。
  4. 首次安装后，在 iPhone **设置 → 通用 → VPN 与设备管理** 中信任你的个人开发者证书。
