# Echooooo DIY ESP32 极客随身录音豆（¥18 ~ ¥45）

一套代码通吃 **5 款主流 ESP32 开发板**，支持 **Mac 端 USB 串口一键无感配网（无需改代码）**、**双 Wi-Fi 自动故障切换（家/公司 + 手机热点）** 与 **双击按键秒切双极客模式（Hands-Free VAD 声控切片 / 按键启停）**。

---

## 1. BOM 物料清单（¥18 起做一颗开源随身录音豆）

| 方案 | 推荐硬件组合 | 参考成本 | 内存 / 麦克风 | PlatformIO 环境名 | 特点 |
|---|---|---|---|---|---|
| **极客超省豆（推荐）** | **ESP32-C3 SuperMini** (¥12) + **INMP441** (¥6) | **¥18** | 0 PSRAM · I2S | `esp32c3_supermini_inmp441` | 拇指大小、原生 USB-C、自带蓝灯与 BOOT 键 |
| **零焊接方糖** | **M5Stack Atom Echo** (ESP32-PICO-D4) | **¥45~68** | 0 PSRAM · 内置 PDM 麦+喇叭 | `m5stack_atom_echo` | 24×24mm 一体化外壳，到手直接刷机零焊接 |
| **主力桌面豆** | **ESP32-S3 DevKitC-1** (¥22) + **INMP441** (¥6) | **¥28** | 8MB PSRAM · I2S | `esp32s3_inmp441` | 完整 15s 大缓冲，抗抖动最强 |
| **穿戴迷你豆** | **Seeed XIAO ESP32S3 Sense** | **¥89** | 8MB PSRAM · 板载 PDM 麦 | `xiao_esp32s3_sense` | 自带 PDM 麦扩展板，可加锂电池佩戴 |
| **经典百元库存** | 任意 **ESP32 WROOM-32** + **INMP441** | **¥22** | 0 PSRAM · I2S | `esp32_inmp441` | 利用吃灰老开发板秒变语音记忆节点 |

---

## 2. 接线图（INMP441 仅需 6 根杜邦线）

> **注意**：`INMP441` 的 `L/R` 引脚务必接 `GND`（锁定左声道），否则采集到的音频为静音；`M5Stack Atom Echo` 与 `XIAO ESP32S3 Sense` 均内置 PDM 麦克风，**无需任何外接接线**。

### A. ¥18 极客豆：`INMP441 -> ESP32-C3 SuperMini`

```text
   INMP441 (MEMS Mic)              ESP32-C3 SuperMini (USB-C)
  +------------------+            +--------------------------+
  | VDD              |----------->| 3V3                      |
  | GND              |----------->| GND                      |
  | L/R              |----------->| GND   (Left Channel)     |
  | SCK (BCLK)       |----------->| GPIO 4                   |
  | WS  (LRCLK)      |----------->| GPIO 5                   |
  | SD  (DOUT)       |----------->| GPIO 6                   |
  +------------------+            | GPIO 8 -> 板载蓝灯 (LED)  |
                                  | GPIO 9 -> 板载 BOOT 键   |
                                  +--------------------------+
```

### B. ¥28 桌面豆：`INMP441 -> ESP32-S3 DevKitC-1`

```text
   INMP441 (MEMS Mic)              ESP32-S3 DevKitC-1
  +------------------+            +--------------------------+
  | VDD              |----------->| 3V3                      |
  | GND              |----------->| GND                      |
  | L/R              |----------->| GND   (Left Channel)     |
  | SCK (BCLK)       |----------->| GPIO 4                   |
  | WS  (LRCLK)      |----------->| GPIO 5                   |
  | SD  (DOUT)       |----------->| GPIO 6                   |
  +------------------+            | GPIO 0 -> 板载 BOOT 键   |
                                  | GPIO 2 -> 外接状态 LED    |
                                  +--------------------------+
```

---

## 3. PlatformIO 一行编译烧录

确保已安装 [PlatformIO CLI](https://platformio.org/install/cli)（`pip install platformio` 或 VSCode PlatformIO 插件），在 `firmware/esp32/` 目录下直接执行：

```bash
cd firmware/esp32

# 1) ¥18 ESP32-C3 SuperMini + INMP441（极客首选）
pio run -e esp32c3_supermini_inmp441 -t upload

# 2) M5Stack Atom Echo（零焊接方糖）
pio run -e m5stack_atom_echo -t upload

# 3) ESP32-S3 DevKitC-1 + INMP441（8MB PSRAM）
pio run -e esp32s3_inmp441 -t upload

# 4) Seeed XIAO ESP32S3 Sense（板载 PDM）
pio run -e xiao_esp32s3_sense -t upload

# 5) 经典 ESP32 WROOM-32 + INMP441
pio run -e esp32_inmp441 -t upload
```

查看串口日志（115200 波特率）：

```bash
pio device monitor -b 115200
```

---

## 4. 零改代码无线/USB 配网（无 USB 热点门户 & Mac 串口一键配网）

本固件内置与 FoloToy AI Passport 完全一致的 **SoftAP 网页配网门户**、**USB 串口一键配网协议（`ECHOBEAN_INFO` / `ECHOBEAN_PROV`）**、**HTTPS/Tailscale 穿透地址解析** 与 **Bonjour/mDNS `_echobean._tcp` 自动发现**，烧录完成后**无需修改 `config.h` 即可配网**：

- **方式 1（零 USB 手机/Mac 无线配网）**：新刷固件无 Wi-Fi 配置（或连续 25 秒连不上网）时，自动开启热点 `Echooooo-ESP32-<MAC后4位>`，手机或电脑连接后浏览器打开 `http://192.168.4.1`（自动弹出 Captive Portal），即可填写主/备 Wi-Fi、`host`（`auto`、局域网 IP 或 `https://...` Tailscale Funnel 地址）、`port`、`token` 与可选 `device_id`（默认按硬件 MAC 自动生成唯一 `esp32-<MAC后6位>`）。
- **方式 2（Mac USB 串口一键配网）**：
  1. 在 Mac 上打开 `Echooooo.app`（确保后端运行中）。
  2. 用 USB-C 数据线将刷好固件的 DIY ESP32 插到 Mac 上。
  3. Mac 端会自动探测串口设备并弹出 **「一键配网」** 面板：输入家庭/办公室 2.4GHz Wi-Fi 名称与密码，点击「写入并配对」。
  4. 固件自动将配置写入芯片 NVS（`echobean_cfg`）并重启；重启后通过 mDNS 自动发现你的 Mac 局域网地址，拔掉数据线接移动电源即可开始随身录音！

### 高级用法：配置双 Wi-Fi（自动回退手机热点）

- **方式 A（串口指令）**：可在串口监视器或脚本发送带 `ssid2` / `pass2` 与 `mode` 的 JSON：
  ```text
  ECHOBEAN_PROV {"ssid":"HomeWiFi","pass":"12345678","ssid2":"iPhoneHotspot","pass2":"87654321","host":"auto","port":8765,"mode":"vad"}
  ```
- **方式 B（编译预置）**：复制 `include/config.example.h` 为 `include/config.h`（已被 `.gitignore` 忽略），填写 `WIFI_SSID`、`WIFI_PASS` 与可选的 `WIFI_BACKUP_SSID`、`WIFI_BACKUP_PASS`。主 Wi-Fi 连接超时后将自动尝试连接备用手机热点。

---

## 5. 双极客采集模式与按键手势

固件默认支持两种模式，**随时双击板载按键（420ms 内连按两次）即可无缝切换并永久记忆在 NVS 中**：

| 模式 | LED 切换提示 | 单击按键 | 长按按键（≥0.9s） | 适用场景 |
|---|---|---|---|---|
| **Hands-Free VAD 声控自动录**（默认） | 快闪 3 下 | 标记当前/下一句为高光（`is_highlight=true`） | 立即强制切片并标为高光上传 | 放桌上/挂胸前，说话自动开录（含 256ms 预录防吞字），静音 1.8s 自动切片推给 Mac |
| **Push/Toggle 按键启停录** | 长亮 1 下 | 按一次开始录（LED 常亮），再按一次立刻停止并上传 | 录音中打高光标签（不中断录音） | 随手口述灵感、备忘录、精准控制录音边界 |

> 更多完整硬件架构与协议字段说明请参阅 [`docs/ESP32_HARDWARE.md`](../../docs/ESP32_HARDWARE.md) 与 [`docs/ESP32_PROTOCOL.md`](../../docs/ESP32_PROTOCOL.md)。
