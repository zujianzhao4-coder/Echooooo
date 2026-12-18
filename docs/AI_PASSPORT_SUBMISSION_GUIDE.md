# FoloToy AI Passport 玩法发布指南（`ai-passport.folotoy.cn`）

本文档为 [**Echooooo**](https://github.com/zujianzhao4-coder/Echooooo)（当前固件版本 `v1.6.0`）适配 **FoloToy AI Passport**（`ESP32-C3` · 8MB Flash · 0 PSRAM）向官方社区平台 `https://ai-passport.folotoy.cn/account/` 提交「**发布新玩法**」的填写模板与注意事项。

> **格式说明（重要）**：经核对 `ai-passport.folotoy.cn` 前端源码，「中文简介」「中文使用方法」「更新日志」均采用**纯文本**按换行原样渲染（`white-space: pre-wrap`），**不解析 Markdown**。若填入 `**`、`###`、反引号 `` ` `` 或 `[文字](链接)`，前台会直接把星号和井号原封不动显示出来。  
> 下方所有 `text` 复制块均已彻底去除 Markdown 符号，可直接全选复制粘贴；其中「使用方法」与「更新日志」中的裸露 `https://...` / `http://...` 链接会被平台自动转为可点击链接（链接前后请保持空格、换行或中文标点，不要用英文圆括号包裹）。

---

## 1. 表单字段直接复制模板（纯文本，零星号）

### 1.1 发布源语言
- 选择：**`中文（默认 · 审核后自动译英）`**

### 1.2 中文标题（`title_zh`，限 2–80 字）
```text
Echooooo 随身记忆工牌
```

### 1.3 玩法分类
- **主分类**：`效率与工具`（备选：`开发者实验`）
- **小分类**：`让 AI 自动判断`（留空即可，提交后平台会结合简介与使用方法自动归类）

### 1.4 中文简介（`description_zh`，限 10–4000 字）
```text
Echooooo 随身记忆工牌是开源本地个人声音知识库 Echooooo 为 FoloToy AI Passport 打造的专用随身录音与记忆固件（v1.6.0），让开源工牌变成零月费的生产力工具——不再吃灰、不再聊完即焚，也无需支付高额商业录音硬件订阅费。

【核心亮点】

1. 本地 ¥0 高精度转写与知识沉淀
录音回传至同局域网 Mac 桌面端 Echooooo.app，默认由本地 SenseVoiceSmall（int8）离线推理转写（也支持 mlx-whisper、whisper-cli 或自带 API Key），原始音频与逐字稿 100% 留在本地。自动整理为 Obsidian 每日笔记、NotebookLM 知识包，并支持同步至 Google Drive 与「问问过去的自己」跨天联合检索。

2. 专为 0-PSRAM 优化的低内存流式引擎 + 5MB 片内离线盲录仓
针对 AI Passport（ESP32-C3 无 PSRAM）采用 120ms 微帧 + 4:1 IMA-ADPCM 实时压缩推流，音频流模块片内 SRAM 占用低于 40 KB；同时划出 8MB Flash 中的 5MB 作为 16 槽位循环离线录音仓（支持掉电保存与 CRC32 校验，断网或地铁外出可盲录约 10.9 分钟，连网或连蓝牙后自动补传），并实时读取 CW2017 电量与内置中文字库屏显。

3. Wi-Fi 与 BLE 5.0 双模切换 + 多方式无感配网
开机支持 4 种接入方式：USB-C 插 Mac 自动弹窗一键配对、FoloToy 官方微信小程序蓝牙配网（BLUFI_FoloPassport）、手机热点配网（Echooooo-Passport / 192.168.4.1），以及外出 BLE 5.0 蓝牙直连手机/Mac 模式。支持保存最多 3 组 2.4GHz Wi-Fi（1 主 2 备）自动容灾切换，并通过 mDNS（_echobean._tcp）自动发现 Mac；当 Wi-Fi 或 Mac 长期不可达时可自动切换蓝牙同步模式保障不断录。

4. 可选 BYOK AI 日报总结
Mac 端支持填入 DeepSeek、火山方舟（豆包）、通义千问、Kimi、OpenAI 等兼容接口生成结构化日报与待办；不填任何 API Key 也可纯离线生成结构化纪要。

【配套客户端与获取方式】

Mac 桌面端：Echooooo-macOS-arm64.dmg（Apple Silicon 原生应用，内置运行时与首次启动引导）
iPhone 与 Apple Watch 伴侣端：支持 BLE 5.0 接收工牌实时音频与离线补传
下载地址（GitHub Releases）：
https://github.com/zujianzhao4-coder/Echooooo/releases/latest
```

### 1.5 中文使用方法（`instructions_zh`，必填，限 8000 字）
```text
请先在电脑安装并打开 Mac 桌面端 Echooooo.app，或准备 iPhone 伴侣端 Echooooo（下载页面：https://github.com/zujianzhao4-coder/Echooooo/releases/latest ）。

【第 1 步：进入配网菜单】
1. 首次开机（尚未保存 Wi-Fi 配置），或开机时按住 DOWN 键，或在待机界面长按 DOWN 键超过 1.2 秒重启，屏幕会进入「选择配网」界面，顶部显示「USB+蓝牙」。
2. 界面提供 4 个选项：USB 直连 Mac 配网、微信蓝牙配网、手机热点配网、蓝牙直连手机 (外出)。按 UP / DOWN 键可切换查看，默认同时开启 USB 串口监听与微信蓝牙广播。

【第 2 步：任选一种方式完成配网或直连】
1. 方式 A（推荐 · USB 插 Mac 一键配对）
用可传输数据的 Type-C 数据线将 AI Passport 连到 Mac，打开 Echooooo.app，软件会自动识别串口并弹出配对窗口、预填当前 Wi-Fi（支持同时写入 1 组主 Wi-Fi 和最多 2 组备用 2.4GHz Wi-Fi）。输入密码点击「一键写入无线配对」，屏幕提示「Wi-Fi 配置已写入」后自动重启，拔掉数据线即可无线使用。

2. 方式 B（官方微信小程序蓝牙配网）
无需插线。在手机微信打开官方小程序「蓝牙配网-FoloToy AI PASSPORT」，搜索并连接蓝牙设备 BLUFI_FoloPassport，选择家里的 2.4GHz Wi-Fi 并输入密码发送，设备连接成功后将自动保存并重启（正常 Wi-Fi 录音模式下会释放蓝牙内存以保障 0-PSRAM 稳定运行）。

3. 方式 C（手机热点兜底配网）
在「选择配网」界面按 UP / DOWN 键选中「手机热点配网」并按 OK 键，屏幕会提示热点名称 Echooooo-Passport。手机连上该热点后，在浏览器打开 http://192.168.4.1 （部分手机会自动弹出配网门户），填入 2.4GHz Wi-Fi 名称与密码提交即可。Mac IP 栏留空即启用自动发现；若路由器隔离组播，可手动填入 Mac 局域网 IP（默认端口 8765）。

4. 方式 D（外出无 Wi-Fi · 蓝牙直连手机或 Mac）
在「选择配网」界面选中「蓝牙直连手机 (外出)」按 OK，或在日常待机界面长按 UP 键超过 1.2 秒，设备会重启切换至 BLE 5.0 蓝牙同步模式（广播名称 Echooooo-Passport）。打开 iPhone 端 Echooooo（或 Mac 端蓝牙直连）即可无 Wi-Fi 实时传音并同步离线闪存片段；在 Wi-Fi 模式下若长期无法连上 Wi-Fi 或 Mac，设备也会自动切换至蓝牙模式避免断录。

【第 3 步：成功标志与自动发现】
1. 连上 2.4GHz Wi-Fi 后，设备会自动通过 mDNS（_echobean._tcp）寻找同一局域网内的 Echooooo.app，无需手动配置 IP。
2. Wi-Fi 模式就绪时，屏幕左上角状态胶囊显示「待机就绪」，主区域提示「按 OK 开始录音」，底部显示 Mac 地址，右上角显示实时电池电量百分比；若暂未找到 Mac 则显示「离线就绪」（仍可按 OK 离线盲录）。
3. 蓝牙模式连上手机后，屏幕显示「蓝牙已连」与「按 OK 蓝牙录音」。

【第 4 步：日常按键操作】
1. 短按 OK 键：开始 / 停止录音（屏幕显示 5 柱实时声纹与计时；未连上 Mac 或手机时自动存入 5MB 片内 Flash 离线仓，联网或连蓝牙后自动补传）。
2. 录音中短按 UP 键：标记高光重点（屏幕边框琥珀色闪烁，自动汇总到 Obsidian 日报重点板块）。
3. 待机时短按 UP 键：循环调节 3 档屏幕亮度（90% / 55% / 28%，30 秒无操作自动微暗省电）。
4. 待机时长按 UP 键超过 1.2 秒：在 Wi-Fi 模式与蓝牙同步模式之间一键切换。
5. 录音中短按 DOWN 键：立即分段提交并触发转写，刷新已存或待传段数。
6. 待机时长按 DOWN 键超过 1.2 秒：重新进入「选择配网」菜单更换网络。

【第 5 步：常见问题与失败排查】
1. 配网后连不上 Wi-Fi：ESP32-C3 仅支持 2.4GHz Wi-Fi，不支持 5GHz Wi-Fi，请核对频段与密码。
2. 一直显示「正在查找 Mac...」或「离线就绪」：确认 Mac 上的 Echooooo.app 正在运行、与工牌在同一路由器局域网且系统防火墙未拦截 8765 端口；如公司/校园网屏蔽 mDNS 组播，可在 USB 配对弹窗或 192.168.4.1 页面填写 Mac 局域网 IP，或长按 UP 键切换蓝牙模式直连。
3. 微信小程序搜不到 BLUFI_FoloPassport：请确认手机蓝牙已开启、工牌正处于「选择配网」界面（正常 Wi-Fi 工作状态下会关闭配网蓝牙以节省 SRAM），可长按 DOWN 键重启进入配网界面后重试。
```

### 1.6 公开源码地址（可选）
```text
https://github.com/zujianzhao4-coder/Echooooo
```

### 1.7 更新日志（`changelog_zh`，限 4000 字）
> **首次发布可留空**；若后续发布新版本更新，可参考下方纯文本模板（同样不可带星号/井号）：

```text
v1.6.0 更新内容：
1. 新增外出 BLE 5.0 蓝牙直连手机/Mac 同步模式，支持待机长按 UP 键一键切换，以及 Wi-Fi/Mac 不可达时自动故障转移至蓝牙模式。
2. 升级 5MB 片内 Flash 离线循环录音仓，支持 16 槽位掉电保存与 CRC32 校验，并在联网、蓝牙或 USB 接入时自动逐段补传。
3. 新增最多 3 组 2.4GHz Wi-Fi（1 主 2 备）自动容灾重连与屏幕内置中文字库界面，消除乱码并完善声纹与高光闪烁反馈。
```

---

## 2. 上传材料与发布前核对清单

1. **固件文件（必填，`.bin` ≤ 8 MB）**：
   - 使用 GitHub Releases 发布的 **`Echooooo-AI-Passport-full.bin`**（由 `idf.py merge-bin` 生成的 `0x0` 单文件合并固件）。
   - 若直接通过平台后台或仓库内置网页刷机工具刷入，均对应偏移地址 `0x0`。
2. **玩法图片（必填，最多 5 张，自动居中裁剪为 3:4 竖版）**：
   - 平台表单要求**至少上传 1 张封面图**，且所有上传图片会被**自动居中裁剪为 3:4 竖版**（单张 ≤ 10 MB，JPG / PNG / WebP）。
   - **不要直接拿横屏电脑截图做第 1 张封面**（如直接传 `docs/assets/preview_records.png` 会被居中裁掉左右两侧），建议先拍一张竖版 FoloToy AI Passport 实机亮屏照片做第 1 张封面，再用仓库里的 [`docs/assets/preview_records.png`](assets/preview_records.png)、[`docs/assets/preview_devices.png`](assets/preview_devices.png) 或图标素材排版成 3:4 竖版介绍图作为第 2–5 张附图。
3. **同步海外站（`ai-passport.folotoy.com`）注意事项**：
   - 勾选「同时同步发布到海外站」前，需先在 `https://ai-passport.folotoy.cn/account/` 绑定邮箱，并额外填写英文标题、英文简介与英文使用方法。
   - **特别提醒**：平台勾选同步海外站时，要求确认「提交到海外站的固件本身默认语言为英文（开机、菜单与提示文本）」。由于当前 `v1.6.0` 固件内置中文屏显（如「待机就绪」「选择配网」），**首次在国内站发布建议先不要勾选同步海外站**，待后续单独构建英文默认固件后再同步海外站。
4. **本地联调验证（可选）**：
   ```bash
   python3 scripts/simulate_hardware.py --mode folotoy
   ```
