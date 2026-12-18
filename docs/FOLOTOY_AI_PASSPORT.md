# FoloToy AI Passport 硬件深度适配指南（ESP32-C3 · 0 PSRAM · 零重编开箱即用）

Echooooo 已为开源透明铭牌硬件 [**FoloToy AI Passport**](https://github.com/FoloToy/ai-passport) 提供生产级、零重编（Zero-Recompile）社区固件与 ESP-IDF 组件（[`firmware/folotoy-ai-passport/`](../firmware/folotoy-ai-passport/)），全面适配 **ESP32-C3 + 8MB Flash + 0 PSRAM + ESP-IDF v5.5.3**：**SoftAP 网页配网、mDNS `_echobean._tcp` 自动发现 Mac、ST7789P3 LVGL 9 暗色圆角界面、120ms 微帧 4:1 IMA-ADPCM 实时推流、GPIO0 三键打标与 CW2017 电量遥测**。

---

## 1. 硬件规格与精确引脚定义（对应 `main/bsp_pins.h`）

| 子系统 | 芯片 / 接口 | 精确引脚 / 地址 / 参数 | 备注 |
|---|---|---|---|
| **主控 MCU** | ESP32-C3 (RISC-V 160MHz) | 8 MB Flash (`partitions.csv`) · **0 KB PSRAM (`CONFIG_SPIRAM=n`)** | 仅片内 SRAM，禁止分配 `> 32 KB` 大音频缓存 |
| **音频编解码** | ES8311 | `I2C0`：`SCL=GPIO7`、`SDA=GPIO10`、`addr=0x18`<br>`I2S0`：`DOUT=GPIO2`、`WS=GPIO3`、`DIN=GPIO4`、`BCLK=GPIO5`、`MCLK=GPIO6` | 16 kHz / 16-bit / 单声道采集（MCLK=256×Fs） |
| **电量计** | CW2017 | `I2C0`：`addr=0x63`（与 ES8311 共用 `I2C0`） | 读取 `0x04/0x05` SOC 百分比与 `0x02/0x03` 电芯电压 |
| **显示屏** | ST7789P3 2.4" (240×320 RGB565) | `SPI2_HOST`：`MOSI=GPIO9`、`SCLK=GPIO8`、`CS=GPIO1`、`DC=GPIO20`、`RST=-1`、`BL=GPIO21` | `80MHz`、SPI Mode 0、`INVERT_COLOR=1`，含厂商初始化序列 |
| **三键交互** | 电阻分压阶梯按键 | `GPIO0`（`ADC1_CH0`）连续毫伏窗口：`UP` `0..150 mV`、`DOWN` `151..447 mV`、`OK` `448..1900 mV`、`RELEASED` `>= 1900 mV` | 与官方 `BSP_BTN_MV_TABLE` 连续对齐，键间无死区 |
| **调试接口** | USB Serial / JTAG | `GPIO18` / `GPIO19`（`CONFIG_ESP_CONSOLE_USB_SERIAL_JTAG=y`） | 用于烧录、日志监控与串口输出 |

> **关键总线约束**：`ES8311 (0x18)` 与 `CW2017 (0x63)` 共享同一条 `I2C0` 总线（`GPIO7 / GPIO10`）。若接入官方 `FoloToy/ai-passport` 或 `xiaozhi` BSP，请通过 `shared_i2c_bus` 复用已有总线句柄，切勿重复调用 `i2c_new_master_bus`。

---

## 2. 零重编开箱配网与 mDNS 自动发现（`main/echobean_provisioning.c`）

默认 `Kconfig.projbuild` 将 `CONFIG_ECHOBEAN_WIFI_SSID` 设为 `""`、`CONFIG_ECHOBEAN_SERVER_HOST` 设为 `"auto"`，社区用户可直接刷入预编译固件而无需重编：

1. **NVS 持久化配置（`echobean_cfg`）**：保存 `wifi_ssid`、`wifi_pass`、`server_host`（留空或 `"auto"` 表示启用 mDNS）、`server_port`（默认 `8765`）、`pairing_token`、`device_name`。
2. **SoftAP 强制门户配网**：
   - 开机若 NVS 无 Wi-Fi 凭据，或在开机 / 待机时 **长按 `DOWN` 键超过 1200ms**，设备立即启动开放热点 **`Echooooo-Passport`**（IP `192.168.4.1`）。
   - 内置 `esp_http_server`（`GET /`、`POST /save`）及 Captive Portal 重定向（`/generate_204`、`/hotspot-detect.html`、`/connecttest.txt`、`/ncsi.txt` 及 404 跳转 + 轻量 UDP 53 DNS 解析），手机连接热点后自动弹出配置页。
   - 表单支持填写 2.4GHz Wi-Fi SSID/密码、可选 Mac LAN IP（留空自动发现）、端口、配对口令与设备名；保存写入 NVS 后自动重启并连接 Wi-Fi。
3. **mDNS 自动发现 Mac 后端**：
   - Wi-Fi STA 连接成功后，若 `server_host` 为空或 `"auto"`，固件调用 `mdns_query_ptr("_echobean", "_tcp", 3000, 4, &results)` 自动解析 Mac 端广播的 `_echobean._tcp.local` IPv4 与端口，并通过 `echobean_streamer_update_endpoint()` 热更新服务端地址。
   - 若 Mac 晚于设备启动，主循环每 5 秒自动重试 mDNS 发现；心跳失败时也会自动重新发现。

---

## 3. ST7789P3 LVGL 9 圆角安全界面（`main/passport_ui.c`）

- **硬件驱动**：SPI2 80MHz + `esp_lcd_new_panel_st7789` + ST7789P3 厂商寄存器序列（`0xB2, 0xB7, 0xBB, 0xC0, 0xC2, 0xC3, 0xC4, 0xC6, 0xD0, 0xD6, 0xE0, 0xE1`）+ LEDC `GPIO21` PWM 背光 + `esp_lvgl_port` 单 DMA 缓冲（`240 × 20`，`swap_bytes = true`）。
- **圆角安全与无乱码设计**：
  - 全屏采用 `#060A14` 深色背景与靛蓝/青绿点缀，四周预留 **`20px` 安全边距**（适配 Passport 透明外壳 30px 大圆角）。
  - 因 LVGL 内置 `Montserrat 14/20` 字体不含中文点阵，界面全部采用 **ASCII + LVGL 内置 `LV_SYMBOL_*` 矢量符号**（如 `READY`、`REC`、`SYNC`、`SETUP AP`、`BAT 82%`、`Wi-Fi: Echooooo-Passport`、`http://192.168.4.1`、`MAC: 192.168.x.x`）。
  - 收到后端 `chunk_committed` 的 `transcript` 时，通过 `passport_ui_format_transcript_ascii()` 转为安全摘要（英文直接显示片段，中文显示 `#N [STAR] CN (M chars)`），确保屏幕**零 `□□□` 豆腐块**。
- **线程安全**：所有 LVGL 更新均经过 `lvgl_port_lock(0)` / `lvgl_port_unlock()`，严禁在 ISR 中直接操作 LVGL。

---

## 4. 为什么 0 PSRAM 必须采用 120ms 微帧 + IMA-ADPCM 流式传输（< 40 KB 内存占用）

[`firmware/esp32/`](../firmware/esp32/) 面向带 8MB PSRAM 的 ESP32-S3，可在片外 PSRAM 中攒满 15 秒整段 PCM16（`16000 × 2 × 15 = 480 KB`）后走 HTTP 上传。但 **FoloToy AI Passport 没有 PSRAM**：ESP32-C3 启动 Wi-Fi STA、LWIP、FreeRTOS、HTTP/WebSocket 与 ST7789P3 LVGL 驱动后，可用片内 SRAM 非常紧张，任何 `> 32 KB` 的环形缓冲都极易导致堆碎片化或 OOM。

因此 [`echobean_streamer.c`](../firmware/folotoy-ai-passport/main/echobean_streamer.c) 采用 **微帧直推 + 4:1 IMA-ADPCM** 架构：

1. **120ms 微帧采集**：I2S0 以 30ms DMA 子块（480 samples）连续读取，凑满 **120ms**（`1,920 samples = 3,840 B` raw PCM16）后立即编码发送，按钮 `flush` 响应延迟 `≤ 30 ms`。
2. **内联 4:1 IMA-ADPCM 编码**：将 `3,840 B` PCM16 实时压缩为 **`960 B`** 无头 4-bit IMA-ADPCM（`low_nibble_first=True`，与后端 [`backend/transcriber.py`](../backend/transcriber.py) 的 `_decode_raw_ima_adpcm_to_pcm16` 逐位对齐），Wi-Fi 带宽与队列内存直接降低 **75%**（仅 `8 KB/s`）。
3. **块边界状态同步**：默认 `chunk_sec=15` 对应 `120,000 B = 125 × 960 B`（整除零余数）。每次触发 `chunk_sec` 自动切片、`flush` 或 `stop` 时，固件同步重置 `(predictor=0, step_index=0)`，确保后端每段音频独立解码不产生直流漂移。

### 音频流式模块内存预算（总计 < 40 KB）

| 内存项 | 用途 | 占用大小 |
|---|---|---|
| `pcm_frame[1920]` | 单帧 120ms PCM16 暂存 | `3,840 B` |
| `adpcm_frame[960]` | 单帧 120ms IMA-ADPCM 输出暂存 | `960 B` |
| `tx_queue` (`8 × 964 B`) | 8 帧（960ms）防抖发送队列，吸收 Wi-Fi ACK 抖动 | `7,712 B` |
| `ws_rx_buf` + JSON 拼装缓冲 | WebSocket 回执（含 `transcript`）解析与控制帧格式化 | `< 2.0 KB` |
| `esp_websocket_client` RX/TX 缓冲 | `CONFIG_WS_BUFFER_SIZE=2048` | `2,048 B` |
| FreeRTOS 任务栈 | `eb_audio` (3584 B) + `eb_ws_tx` (4096 B) | `7,680 B` |
| **音频推流链路合计** | **无任何 `> 32 KB` 大缓冲** | **~24.2 KB（< 40 KB）** |

---

## 5. 按键映射、屏幕状态与后端协议对齐

| 触发源 | 设备动作 / WebSocket 帧 | 服务端行为与响应 | ST7789P3 屏幕显示 |
|---|---|---|---|
| **开机 / 长按 DOWN (>1.2s)** | 进入 SoftAP `Echooooo-Passport` (`192.168.4.1`) | 用户网页配置 Wi-Fi 并保存至 NVS | `SETUP AP` + `Wi-Fi: Echooooo-Passport` + `http://192.168.4.1` |
| **Wi-Fi 连接成功** | mDNS 查询 `_echobean._tcp` 并 `POST /api/devices/register` | 在 Mac 端「设备」卡片展示设备、电量与在线状态 | `READY` + `MAC: 192.168.x.x` |
| **每 30s 定时** | 读取 CW2017 (`0x63`) SOC% → `POST /api/devices/{device_id}/heartbeat` | 更新 Mac 端电池百分比与心跳在线状态 | 刷新右上角 `BAT XX%` |
| **OK 键（开始）** | 连接 `WS /ws/ingest/stream` 并发送 `start`（`codec="adpcm"`, `chunk_sec=15`, `sync=true`），持续推送 `960 B` 帧 | 服务端按 `chunk_sec` 自动切片并转写 | `REC 00:00` 实时计时 |
| **UP 键（高光）** | 发送控制帧 `{"type": "highlight", "note": "passport_up_key"}` | 当前分片标记 `is_highlight=true`，返回 `{"ok": true, "event": "highlight_recorded"}` | 徽章闪烁 `STAR *` |
| **DOWN 键（短按提交）** | 立即编码残余样本、重置 ADPCM 状态并发送 `{"type": "flush"}` | 立即提交当前分片到 SenseVoice ASR，返回 `chunk_committed`（含 `transcript`） | `SYNCING...` → 更新 `LAST SEGMENT` |
| **OK 键（停止）** | 发送 `{"type": "stop"}` 并优雅断开 WebSocket | 提交尾段音频，写入 Obsidian Daily 与 NotebookLM | `READY` + `Segments: N` |

---

## 6. 两种集成方式（独立烧录 / 嵌入官方 BSP）

### 方式 A：独立编译烧录 `firmware/folotoy-ai-passport/`（推荐）

要求已安装 **ESP-IDF v5.5.3**（兼容 `>=5.2`，含 Component Manager）：

```bash
cd firmware/folotoy-ai-passport
idf.py set-target esp32c3
idf.py build flash monitor
```

默认无需修改 `menuconfig`（如需预置公司/家庭 Wi-Fi，也可在 `idf.py menuconfig` → `Echooooo Configuration` 中填写）。

### 方式 B：嵌入官方 `FoloToy/ai-passport` BSP 或 `xiaozhi-esp32`

如果您的 Passport 已运行官方 `FoloToy/ai-passport` 或 `xiaozhi` 工程（已初始化 `ST7789P3 + LVGL`、`I2C0` 和 `ES8311`），只需把 `echobean_streamer.h`、`echobean_streamer.c`、`echobean_provisioning.h/.c` 与 `bsp_pins.h` 作为组件加入工程：

1. **复用共享 I2C 总线与麦克风流水线**：初始化配置中设置 `init_audio_hw = false`，并将 BSP 已创建的 `i2c_master_bus_handle_t` 赋给 `cfg.shared_i2c_bus`（避免 `I2C0` 冲突）。
2. **喂入 PCM16**：在现有音频采集回调中将 16kHz 单声道 `int16_t` 样本传入 `echobean_streamer_push_pcm16(pcm, samples)`，流式组件会在内部完成 120ms 组帧与 4:1 IMA-ADPCM 编码。
3. **挂载状态与转写回调**：实现 `status_cb` 与 `transcript_cb` 并在 `lvgl_port_lock` 下更新屏幕状态（`READY` / `REC` / `SYNCING`）与最近分片摘要。
4. **绑定物理三键**：在 BSP 按键回调中分别调用 `echobean_streamer_start()` / `stop()`（`OK`）、`echobean_streamer_send_highlight("passport_up_key")`（`UP`）与 `echobean_streamer_send_flush()`（`DOWN`）。

---

## 7. 本地单元测试与无实体板端到端验证

### 7.1 主机端 C 核心逻辑单元测试（无需 ESP-IDF 工具链）

验证 4:1 IMA-ADPCM 编码/复位、CW2017 SOC/电压换算、GPIO0 连续毫伏按键表、`chunk_committed` JSON 解析与配网表单解码：

```bash
cc -std=c11 -Wall -Wextra -Werror -Ifirmware/folotoy-ai-passport/main \
  firmware/folotoy-ai-passport/tests/test_host_logic.c \
  firmware/folotoy-ai-passport/main/echobean_streamer.c \
  firmware/folotoy-ai-passport/main/echobean_provisioning.c \
  firmware/folotoy-ai-passport/main/echobean_blufi.c \
  firmware/folotoy-ai-passport/main/echobean_ble_audio.c \
  firmware/folotoy-ai-passport/main/echobean_offline_store.c \
  firmware/folotoy-ai-passport/main/passport_ui.c \
  -lm -o /tmp/test_passport_host && /tmp/test_passport_host
```

### 7.2 无实体板端到端验证（`--mode folotoy`）

无需刷机或连接实体 FoloToy AI Passport，即可使用仓库自带模拟器在 Mac 上完整验证设备注册、CW2017 电量心跳、`120ms` 4:1 IMA-ADPCM 流式推流、`UP` 键高光与 `DOWN` 键 `flush` 中文转写全链路：

```bash
# 1. 先确保 Echooooo 后端或 Echooooo.app 已在 8765 端口运行
python3 -m backend

# 2. 运行 FoloToy AI Passport 硬件模拟验收
python3 scripts/simulate_hardware.py --mode folotoy
```

预期验收输出要点：
- 注册设备 `sim-folotoy-passport-01`（`vendor="esp32"`, `metadata={"board": "folotoy-ai-passport", "codec": "es8311", "psram_kb": 0}`）
- 上报模拟 CW2017 电量心跳（`battery_pct=82`）
- 实时合成中文语音并按 `<= 120 ms`（`<= 960 B` IMA-ADPCM）微帧推送至 `WS /ws/ingest/stream`
- 中途发送 `{"type": "highlight", "note": "Passport UP 重点标记"}` 并断言服务端返回 `event="highlight_recorded"`
- 发送 `{"type": "flush"}` 并断言服务端返回 `ok=true`、`event="chunk_committed"`、`is_highlight=true` 且 `transcript` 包含非空中文转写文本
