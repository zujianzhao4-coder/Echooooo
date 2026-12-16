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
2. **专为 0-PSRAM 优化的低内存流式引擎**：针对 AI Passport（ESP32-C3 无 PSRAM）采用 **120ms 微帧 + 4:1 IMA-ADPCM** 实时压缩推流（仅占 `< 40 KB` 片内 SRAM），稳定连录不 OOM；同时实时读取 CW2017 电量并在屏幕同步展示状态与转写回显。
3. **免折腾配网与零配置找 Mac**：开机即配网，支持 **SoftAP 网页配网** + **mDNS（`_echobean._tcp`）自动发现 Mac**，无需手动查代码或改配置。
4. **BYOK AI 日报总结（可选）**：Mac 端支持填入 DeepSeek、豆包（火山方舟 Ark）、通义千问、Kimi、OpenAI 等兼容接口生成结构化日报与待办；不填任何 API Key 也可纯离线生成结构化纪要。

### 配套 Mac 桌面端
前往 GitHub Releases 下载并安装 `Echooooo-macOS-arm64.dmg`（Apple Silicon 原生应用，内置运行时，首次启动自带 3 步引导并支持国内镜像一键下载 228.5 MB 语音模型）：
https://github.com/zujianzhao4-coder/Echooooo/releases/latest
```

---

### 中文使用方法（按平台 5 步配网规范编写，可直接复制）

```markdown
请先确保同一局域网内的 Mac 已安装并启动 **Echooooo.app**（下载地址：https://github.com/zujianzhao4-coder/Echooooo/releases/latest ）。

### 第 1 步：进入配网模式
- **首次开机**：设备内无 Wi-Fi 配置时，开机后会自动开启配网热点。
- **重新配网**：开机状态下，**长按 `DOWN` 键超过 1.2 秒**，即可强制进入配网模式。

### 第 2 步：连接配网热点并打开配网页
- 使用手机或电脑搜索并连接设备发出的 Wi-Fi 热点：**`Echooooo-Passport`**。
- 打开手机或电脑浏览器，访问配网地址：**`http://192.168.4.1`**。

### 第 3 步：提交 Wi-Fi 与 Mac 服务端参数
- 在配网页面中输入要连接的 **2.4GHz Wi-Fi 名称与密码**（注意：ESP32-C3 仅支持 2.4GHz 频段）。
- **Mac IP（可选）**：**推荐留空**——保存后设备将通过 mDNS（`_echobean._tcp`）自动发现同一局域网内运行 Echooooo 的 Mac；若跨子网或路由器屏蔽 mDNS，可手动填入 Echooooo「设备」页面展示的 Mac 局域网 IP（端口默认 `8765`；若 Mac 端设置了配对口令可一并填写）。
- 点击提交保存配置，设备将自动重启并连接 Wi-Fi。

### 第 4 步：配网成功标志
- 屏幕主界面显示 **`READY`** 以及已发现/绑定的 **Mac IP**，右上角正常显示 **CW2017 电池电量百分比**，即表示连接就绪。
- 同时在 Mac 端 `Echooooo.app` 的「设备」页面中可以看到 `FoloToy AI Passport` 在线状态卡片。

### 第 5 步：日常按键操作与失败处理
- **短按 `OK` 键**：**开始 / 停止录音**（屏幕实时显示当前状态与已提交片段数）。
- **短按 `UP` 键**：**标记高光重点**（当前录音片段会被标星，自动提取到 Obsidian 日报「重点与灵感」板块）。
- **短按 `DOWN` 键**：**立即分段提交并刷新**（将当前已录内容立即送往 Mac 转写，并在屏幕回显最新转写状态）。
- **长按 `DOWN` 键（> 1.2 秒）**：**重新进入配网模式**（再次打开 `Echooooo-Passport` 热点）。

**常见问题与失败排查：**
1. **配网后连不上 Wi-Fi**：请确认填写的是 **2.4GHz Wi-Fi**（不支持 5GHz），且密码无误、无中文/特殊隐藏热点限制。
2. **一直提示未找到 Mac**：请确认 Mac 上的 `Echooooo.app` 正在运行、与工牌处于同一路由器局域网，且 macOS 防火墙未拦截 `8765` 端口；若路由器禁用了 mDNS 组播，请长按 `DOWN` 重新访问 `http://192.168.4.1`，手动填入 Mac IP。
3. **屏幕电量或录音异常**：请尝试重新插拔供电或长按复位后重启；确认刷机时固件烧录偏移地址为 `0x0`。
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
