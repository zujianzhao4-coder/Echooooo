# Echooooo iOS 分享菜单一键入库指南

本方案使用系统自带 **「快捷指令（Shortcuts）」+ `echobean://` URL Scheme**，**无需付费苹果开发者账号**、**无需 App Groups / Share Extension**，即可在抖音、YouTube、Bilibili、小红书、Safari 等任意 App 的「分享菜单（Share Sheet）」中一键将视频或网页存入 Echooooo 并同步至 Mac。

---

## 一、创建「存入 Echooooo」快捷指令（仅需 3 步）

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

### 操作详细参数

1. **脚本/网页 → `URL 编码`（URL Encode）**
   - 输入选择：**快捷指令输入**（Shortcut Input）。
   - 作用：将抖音分享口令、中文标题及 `&`、`?`、`=` 等特殊字符安全转义。
2. **脚本/网页 → `打开 URL`（Open URLs）**
   - 地址填写：`echobean://clip?url=`，然后紧接着插入上一步的输出变量 **「URL 编码后的文本」**。
   - 若希望每次附带一条自定义备注，也可以把地址写成：
     `echobean://clip?url=[URL 编码后的文本]&note=[询问输入]`。
3. 点击右上角 **「完成」** 保存。

---

## 二、日常使用方式

### 方式 1：系统分享菜单（推荐）
1. 在 **YouTube / B站 / 小红书 / Safari** 中点击「分享」→「更多」→ 选择 **「存入 Echooooo」**。
2. 在 **抖音** 中点击「分享」→「分享到 / 更多（系统分享）」→ 选择 **「存入 Echooooo」**；若抖音只提供「复制链接」，直接复制后打开 Echooooo App 点击 **「添加视频链接」**，App 会自动从剪贴板识别并提取 `https://v.douyin.com/...` 链接。
3. Echooooo 收到 `echobean://clip?url=...` 后，会自动识别平台来源（`douyin` / `youtube` / `bilibili` / `xiaohongshu` / `web`）并静默提交至 Mac 端 `POST /api/clip` 下载转写。

### 方式 2：锁屏 / 灵动岛 / 行动按钮快速高光打标（可选）
你可以再建一个名为 **`Echooooo 高光打标`** 的快捷指令，仅需 1 个操作：
- **打开 URL**：`echobean://highlight?note=`（或配合「听写文本 / 询问输入」传入备注）

可将该快捷指令绑定到 iPhone 行动按钮（Action Button）、锁屏小组件或背面轻点，开会或散步时盲操打标重要灵感。

---

## 三、常见平台链接识别说明

| 平台 | 常见链接形式 | Echooooo 识别 `source_app` |
| --- | --- | --- |
| 抖音 | `https://v.douyin.com/...`、`www.douyin.com/...`（含中文分享文案） | `douyin` |
| YouTube | `https://www.youtube.com/watch?v=...`、`https://youtu.be/...` | `youtube` |
| Bilibili | `https://www.bilibili.com/video/BV...`、`https://b23.tv/...` | `bilibili` |
| 小红书 | `https://www.xiaohongshu.com/...`、`https://xhslink.com/...` | `xiaohongshu` |
| 其他网页 | 任意 `http://` / `https://` 链接 | `web` |

---

## 四、零付费账号编译与安装提示

1. 使用 Mac 上的 Xcode 打开 `ios/EchoBean.xcodeproj`。
2. 在左侧导航选中 `EchoBean` Target → **Signing & Capabilities** → `Team` 选择你的免费个人 Apple ID（Personal Team），`Bundle Identifier` 可改为个人唯一后缀（如 `com.<yourname>.echobean`）。
3. 工程 `EchoBean.entitlements` 保持空 `<dict/>`，不启用 iCloud / App Groups / Push 等任何付费 Capability，直接连接 iPhone 按 `Cmd + R` 即可运行。
4. 首次安装后，在 iPhone **设置 → 通用 → VPN 与设备管理** 中信任你的个人开发者证书。
