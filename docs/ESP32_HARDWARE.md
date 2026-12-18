# Echooooo ESP32 开源参考硬件指南

Echooooo 提供开箱即用的开源参考固件（[`firmware/esp32/`](../firmware/esp32/)），支持 **ESP32-C3 SuperMini + INMP441**、**M5Stack Atom Echo**、**ESP32-S3 + INMP441**、**Seeed Studio XIAO ESP32S3 Sense（板载 PDM）** 以及 **通用 ESP32 WROOM-32 + INMP441** 五种硬件方案，整套 BOM 成本 **¥18 – ¥89**（同时支持 [Web Flasher](flasher/index.html) 浏览器刷机或 PlatformIO 编译）。

---

## 1. 硬件 BOM 选型（¥18 – ¥89）

| 方案 | PlatformIO 环境 | 主控开发板 | 麦克风 | 预估成本 | 适用场景 |
|---|---|---|---|---|---|
| **方案 1（超低成本拇指板）** | `esp32c3_supermini_inmp441` | ESP32-C3 SuperMini（0 PSRAM） | INMP441 I2S | ~¥18 | 随身极简、USB-C 串口/SoftAP 配网 |
| **方案 2（零焊接方糖）** | `m5stack_atom_echo` | M5Stack Atom Echo（ESP32-PICO-D4） | 内置 SPM1423 PDM | ~¥45 – ¥68 | 成品外壳、零焊接即刷即用 |
| **方案 3（桌面主力）** | `esp32s3_inmp441` | ESP32-S3-DevKitC-1（N8R8 / N16R8 含 PSRAM） | INMP441 I2S | ~¥28 – ¥50 | 桌面全天候拾音、15s 连续大缓存 |
| **方案 4（穿戴免焊）** | `xiao_esp32s3_sense` | Seeed Studio XIAO ESP32S3 Sense | 板载 MSM261 PDM | ~¥60 – ¥89 | 领夹/吊坠随身录音、8MB PSRAM + 电池管理 |
| **方案 5（经典入门）** | `esp32_inmp441` | 通用 ESP32 DevKit v1（WROOM-32） | INMP441 I2S | ~¥22 – ¥32 | 盘活存量开发板、自动适配 DRAM 分片 |

可选配件：
- 3.7V 400–800mAh LiPo 软包电池 + JST PH 2.0 线束（~¥8，XIAO ESP32S3 自带充电电路）
- 6×6mm 轻触按键（可使用板载 `BOOT / GPIO 0` 按键免焊触发 `is_highlight=true`）
- 3D 打印卡扣式领夹外壳或热缩管保护套（~¥3）

---

## 2. 接线说明（严格对应 `include/board_presets.h`）

### 方案 A：ESP32-S3 DevKitC-1 + INMP441（`esp32s3_inmp441`）

```text
INMP441              ESP32-S3 DevKitC-1
───────              ──────────────────
VDD    ───────────►  3V3
GND    ───────────►  GND
L/R    ───────────►  GND   (左声道；切勿悬空，否则易引入杂音)
SCK    ───────────►  GPIO 4  (I2S BCLK)
WS     ───────────►  GPIO 5  (I2S LRCLK / Word Select)
SD     ───────────►  GPIO 6  (I2S Data In)
                     GPIO 0  ◄── 板载 BOOT 按键 (触发高光打标)
                     GPIO 2  ──► 可选外接状态 LED (+220Ω 电阻)
```

> 注意：DevKitC-1 避开了 GPIO 26–37（Octal Flash/PSRAM 占用）与 GPIO 19/20（USB CDC），GPIO 4/5/6 为完全空闲的安全引脚。

### 方案 B：Seeed XIAO ESP32S3 Sense（`xiao_esp32s3_sense`）

将 Sense 扩展板直接扣合在 XIAO ESP32S3 主板上即可，**无需任何杜邦线焊接**：

| 外设功能 | GPIO 引脚 | 说明 |
|---|---|---|
| PDM CLK | `GPIO 42` | 扩展板 B2B 固定引脚 |
| PDM DATA | `GPIO 41` | 扩展板 B2B 固定引脚 |
| 高光按键 | `GPIO 0` | 板载 `BOOT` 轻触按键（低电平有效） |
| 状态指示灯 | `GPIO 21` | 板载橙色 User LED（低电平点亮） |

### 方案 C：通用 ESP32 WROOM-32 + INMP441（`esp32_inmp441`）

| INMP441 引脚 | ESP32 引脚 | 说明 |
|---|---|---|
| `VDD` | `3V3` | 严格使用 3.3V，切勿接 5V |
| `GND` | `GND` | 共地 |
| `L/R` | `GND` | 绑定左声道 |
| `SCK` | `GPIO 26` | I2S 位时钟 BCLK |
| `WS` | `GPIO 25` | I2S 帧时钟 LRCLK |
| `SD` | `GPIO 33` | I2S 数据输入 |
| 高光按键 / LED | `GPIO 0` / `GPIO 2` | 复用板载 BOOT 键与蓝色 LED |

---

## 3. PlatformIO 3 步烧录指南

> 也支持直接用 **Arduino IDE 2.x** 编译：选择对应 ESP32 开发板并将 `src/main.cpp` 与 `include/` 头文件放入同一 Sketch 目录即可（零第三方库依赖）。

### Step 1：配置 Wi-Fi 与 Mac 服务端地址

```bash
cd firmware/esp32
cp include/config.example.h include/config.h
```

编辑 `include/config.h`（已被 `.gitignore` 忽略，不会泄漏密码）：

```c
#define WIFI_SSID "你的Wi-Fi名称"
#define WIFI_PASS "你的Wi-Fi密码"
#define ECHOBEAN_HOST "192.168.1.100"   // 替换为 Echooooo Mac 端的局域网 IP
#define ECHOBEAN_PORT 8765
#define ECHOBEAN_DEVICE_ID "esp32-s3-desk01"
#define ECHOBEAN_DEVICE_TOKEN ""        // 若 Mac ~/.config/echooooo/config.json 设置了 pairing_token 则填入一致字符串
```

### Step 2：编译并烧录固件

按所用硬件选择对应环境之一执行：

```bash
# 方案 A: ESP32-S3 + INMP441
pio run -e esp32s3_inmp441 -t upload

# 方案 B: Seeed XIAO ESP32S3 Sense (PDM)
pio run -e xiao_esp32s3_sense -t upload

# 方案 C: 通用 ESP32 + INMP441
pio run -e esp32_inmp441 -t upload
```

### Step 3：查看串口日志并验证设备上线

```bash
pio device monitor -b 115200
```

成功启动后将看到：
1. `[WiFi] Connected, IP=...`
2. `[Device] Registered (200)` — 自动注册到 `POST /api/devices/register`，此后每 `HEARTBEAT_INTERVAL_SEC`（默认 30s）发送心跳至 `POST /api/devices/{device_id}/heartbeat`。
3. 固件内建 **int16 RMS 静音门限**（`VAD_RMS_THRESHOLD`）：安静时段在端侧直接跳过上传并累计 `saved_silence_sec`；检测到人声（或按下 `GPIO 0` 高光键）后将 16kHz 16-bit mono `pcm16` 分片通过 `POST /api/ingest/audio` 上传至 Mac 端本地 SenseVoice / Whisper 转录，并支持 `(session_id, seq)` 指数退避重试与服务端去重。

---

## 4. `BasedHardware/omi` BLE Opus 帧兼容说明

对于无 Wi-Fi 随身佩戴场景（参考开源硬件 [`BasedHardware/omi`](https://github.com/BasedHardware/omi) 架构），Echooooo 后端同时兼容 **BLE → 手机中继 → HTTP/WS 入库** 链路：

1. **音频帧规格**：Omi 固件默认通过 BLE GATT Audio Stream Characteristic（`19B10001-E8F2-537E-4F6C-D104768A1214`）推送 **16kHz / mono / Opus（或 16-bit PCM / ADPCM）** 数据包（典型 20ms 帧，每 BLE Notify 含 3-byte 包头 + Opus 负载）。
2. **中继上传对齐**：中继端（iPhone / Mac BLE 桥接）剥离 BLE 3-byte 序号头并拼接为连续 Ogg/Opus 或 raw `opus` / `pcm16` / `adpcm` 分片后，可直接提交至：
   - `POST /api/ingest/audio`：设置 `device_type=omi`、`codec=opus`（或 `pcm16` / `adpcm`）、`sample_rate=16000`、`channels=1`，并携带 `device_id`、`session_id`、`seq`。
   - `WS /ws/ingest/stream`（及兼容别名 `WS /ws/ingest/esp32`）：发送 `{"type": "start", "device_type": "omi", "codec": "opus", "sample_rate": 16000, "channels": 1}` 后持续推送二进制帧。
3. **设备注册**：BLE 中继可在设备连接时代表硬件调用 `POST /api/devices/register`（`vendor="omi"`，`transport="ble"`）以在 Echooooo Mac 端展示电量与在线状态。

更多流式协议与无 PSRAM 硬件适配细节请参见 [`FOLOTOY_AI_PASSPORT.md`](FOLOTOY_AI_PASSPORT.md)、[`ESP32_PROTOCOL.md`](ESP32_PROTOCOL.md) 与 [`API_CONTRACT.md`](API_CONTRACT.md)。
