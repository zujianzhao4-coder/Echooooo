# FoloToy AI Passport 玩法发布指南（`ai-passport.folotoy.cn`）

本文档为 [**Echooooo**](https://github.com/zujianzhao4-coder/Echooooo) 适配 **FoloToy AI Passport**（`ESP32-C3` · 8MB Flash · 0 PSRAM）向官方社区平台 `https://ai-passport.folotoy.cn/account/` 提交「**发布新玩法**」的标准填写模板与审核检查清单。下文所有字段均可直接复制粘贴到表单中。

---

## 1. 表单字段一键复制模板

### 玩法名称
```text
Echooooo 随身记忆工牌
```

### 推荐主分类
- **首选分类**：`效率与工具`
- **备选分类**：`开发者实验`

### 一句话简介
```text
让 AI Passport 变身零月费随身记忆工牌：120ms 低内存音频直推 Mac，本地 SenseVoice ¥0 转写并自动沉淀至 Obsidian / NotebookLM。
```

### 公开源码仓库
```text
https://github.com/zujianzhao4-coder/Echooooo
```

### 固件包（`0x0` 合并固件）
- **固件文件名**：`Echooooo-AI-Passport-full.bin`
- **获取地址**：`https://github.com/zujianzhao4-coder/Echooooo/releases/latest`
- **烧录偏移**：`0x0`（包含 Bootloader、分区表与应用镜像的单文件合并固件，可直接上传至平台或通过 Web/esptool 刷入 `0x0` 地址）

---

### 中文玩法详细介绍（可直接复制）

```markdown
**Echooooo 随身记忆工牌** 是开源本地个人声音知识库 **Echooooo** 为 FoloToy AI Passport 打造的专用玩法固件，让开源硬件真正长出日常生产力——不再吃灰、不再「聊完即焚」，也彻底告别高额的商业录音硬件月度订阅费。

### 核心亮点
1. **本地 ¥0 高精度转写与沉淀**：录音实时回传至同局域网的 Mac 桌面端 `Echooooo.app`，默认由本地 **SenseVoiceSmall（int8）** 离线推理，**永远 ¥0 月费**，原始音频与逐字稿 100% 留在本地；自动整理为 **Obsidian** 每日笔记、**NotebookLM** 知识包，并支持同步至 **Google Drive**。
2. **专为 0-PSRAM 优化的低内存流式引擎 + 5MB 片内离线盲录仓**：针对 AI Passport（ESP32-C3 无 PSRAM）采用 **120ms 微帧 + 4:1 IMA-ADPCM** 实时压缩推流（仅占 `< 40 KB` 片内 SRAM），同时划出 8MB Flash 中的 **5MB 作为离线循环录音区**（断网/地铁/外出可盲录约 10 分钟，回网自动补传），并实时读取 CW2017 电量显示在屏幕上。
3. **三合一无感配网 + 3 组多 Wi-Fi 自动切换 + mDNS 自动找 Mac**：开机即支持 **① USB-C 插 Mac 自动弹窗一键配对**、**② FoloToy 官方微信小程序「蓝牙配网-FoloToy AI PASSPORT」（`BLUFI_FoloPassport`）**、**③ 热点兜底（`Echooooo-Passport` / `192.168.4.1`）**；支持同时保存 **3 组 Wi-Fi（家 / 公司 / 手机热点）**自动容灾回连，也支持通过 **mDNS（`_echobean._tcp`）自动发现 Mac** 或远程 Tunnel 地址回传。
4. **BYOK AI 日报总结（可选）**：Mac 端支持填入 DeepSeek、豆包（火山方舟 Ark）、通义千问、Kimi、OpenAI 等兼容接口生成结构化日报与待办；不填任何 API Key 也可纯离线生成结构化纪要。

### 配套 Mac 桌面端
前往 GitHub Releases 下载并安装 `Echooooo-macOS-arm64.dmg`（Apple Silicon 原生应用，内置运行时，首次启动自带 3 步引导并支持国内镜像一键下载 228.5 MB 语音模型）：
https://github.com/zujianzhao4-coder/Echooooo/releases/latest
```

---

### 中文使用方法（按平台 5 步配网规范编写，可直接复制）

```markdown
请先确保同一局域网内的 Mac 已安装并启动 **Echooooo.app**（下载地址：https://github.com/zujianzhao4-coder/Echooooo/releases/latest ）。

### 第 1 步：开机进入无感配网菜单
- **首次开机**（或开机状态下**长按 `DOWN` 键超过 1.2 秒**），设备会自动进入「配网选择」界面，同时开启 **USB 串口无感配对** 与 **FoloToy 官方蓝牙配网（`BLUFI_FoloPassport`）**。
- 机身可用 `UP` / `DOWN` 键切换查看 3 种方式，默认无需操作即可直接用方式 A 或方式 B 完成配网。

### 第 2 步：任选一种无感方式写入 2.4GHz Wi-Fi
- **方式 A（推荐 · 插线自动弹窗）**：用 Type-C 数据线将 AI Passport 连到 Mac → 打开 `Echooooo.app`，窗口会自动识别设备并弹出配对卡片、预填当前 Wi-Fi → 输入密码点击 **「一键写入无线配对」** 即可（设备屏幕同步提示「Wi-Fi 配置已写入」并自动重启，之后拔掉数据线即可无线使用）。
- **方式 B（官方标准 · 微信小程序蓝牙配网）**：无需插线，在手机微信打开官方小程序 **「蓝牙配网-FoloToy AI PASSPORT」** → 搜索并连接蓝牙设备 **`BLUFI_FoloPassport`** → 选择并填入家里 **2.4GHz Wi-Fi** 名称与密码，发送后设备将自动保存并重启（进入录音模式后会彻底释放蓝牙内存，保障 0-PSRAM 稳定连录）。
- **方式 C（离线兜底 · 手机热点）**：若无微信或海外环境，可在工牌上用 `DOWN` 选到「3. 手机热点配网」按 `OK`，手机连接热点 **`Echooooo-Passport`** 后浏览器访问 **`http://192.168.4.1`** 提交 2.4GHz Wi-Fi（Mac IP 留空即自动发现）。

### 第 3 步：零配置自动发现局域网 Mac
- 设备连上 2.4GHz Wi-Fi 后，会自动通过 **mDNS / Bonjour（`_echobean._tcp`）** 发现同一局域网内运行 `Echooooo.app` 的 Mac，无需手动查 IP 或改端口（若路由器屏蔽组播，可在 Mac 配对弹窗取消勾选自动发现并指定 Mac 局域网 IP，默认端口 `8765`）。

### 第 4 步：配网成功标志
- 屏幕主界面显示 **`已就绪`** 以及已发现/绑定的 **Mac IP**，右上角实时显示 **CW2017 电池电量百分比**，即表示连接就绪。
- 同时在 Mac 端 `Echooooo.app` 的「设备」页面中可以看到 `FoloToy AI Passport` 在线状态卡片。

### 第 5 步：日常人体工学按键与失败处理
- **短按 `OK` 键**：**开始 / 停止录音**（屏幕 5 柱声纹随语音实时律动，显示大字计时与已存片段数）。
- **录音中短按 `UP` 键**：**标记高光重点**（当前片段自动标星，沉淀到 Obsidian 日报「重点标记」板块）；**待机时短按 `UP` 键** 循环调节屏幕亮度（30 秒无操作自动微暗省电）。
- **录音中短按 `DOWN` 键**：**立即分段提交并刷新**（当前内容立刻送往 Mac 转写，并在屏幕回显最新片段状态）。
- **长按 `DOWN` 键（> 1.2 秒）**：**重新进入配网菜单**（更换 Wi-Fi 时一键切换）。

**常见问题与失败排查：**
1. **配网后连不上 Wi-Fi**：请确认填写的是 **2.4GHz Wi-Fi**（ESP32-C3 不支持 5GHz），且密码无误。
2. **一直提示未找到 Mac**：请确认 Mac 上的 `Echooooo.app` 正在运行、与工牌在同一路由器局域网，且 macOS 防火墙未拦截 `8765` 端口；若路由器禁用 mDNS，可在 USB 配对弹窗或热点页手动填入 Mac IP。
3. **微信蓝牙搜不到 `BLUFI_FoloPassport`**：请确认手机蓝牙已开启、工牌当前处于配网界面（正常录音模式会主动关闭蓝牙以节省 SRAM）；若需换网请长按 `DOWN` 键重启进入配网模式。
```

---

## 2. 发布前检查清单与平台提醒

1. **海外站同步提醒（重要）**：
   - 如需将本玩法同步至 FoloToy AI Passport 海外站，**必须先在 `https://ai-passport.folotoy.cn/account/` 账号中心绑定邮箱**，再执行发布或同步操作。
2. **固件与源码一致性核对**：
   - 确认已将对应版本的 **`Echooooo-AI-Passport-full.bin`** 上传至 GitHub Releases 与平台固件上传框（烧录地址 `0x0`）。
   - 确认公开源码仓库地址填写 `https://github.com/zujianzhao4-coder/Echooooo`（硬件原理与协议实现位于 [`docs/FOLOTOY_AI_PASSPORT.md`](FOLOTOY_AI_PASSPORT.md) 与 [`firmware/folotoy-ai-passport/`](../firmware/folotoy-ai-passport/)）。
3. **图标与界面截图素材**：
   - 平台表单要求上传应用图标 / 玩法封面图时，可搭配仓库中的界面预览图（[`docs/assets/preview_records.png`](assets/preview_records.png)、[`docs/assets/preview_devices.png`](assets/preview_devices.png)）展示 Mac 端即时转写、设备电量监控与 Obsidian 日报联动效果；图标可使用 [`mac-app/generate_icon.py`](../mac-app/generate_icon.py) 生成高分辨率 PNG 导出裁剪。
4. **联调自测（可选）**：
   - 发布前可在本机运行硬件模拟器验证后端协议连通性：
     ```bash
     python3 scripts/simulate_hardware.py --mode folotoy
     ```
