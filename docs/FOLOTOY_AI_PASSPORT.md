# FoloToy AI Passport 硬件深度适配指南（ESP32-C3 · 0 PSRAM）

Echooooo 已为开源透明铭牌硬件 [**FoloToy AI Passport**](https://github.com/FoloToy/ai-passport) 提供原生 ESP-IDF 组件与参考工程（[`firmware/folotoy-ai-passport/`](../firmware/folotoy-ai-passport/)），针对其 **ESP32-C3 + 8MB Flash + 无 PSRAM** 架构进行了极低内存流式改造：**端侧零大缓存、120ms 微帧实时 4:1 IMA-ADPCM 压缩、WebSocket 持续推流、GPIO0 三键高光打标与 CW2017 电量遥测**。

---

## 1. 硬件规格与精确引脚定义（对应 `main/bsp_pins.h`）

| 子系统 | 芯片 / 接口 | 精确引脚 / 地址 / 参数 | 备注 |
|---|---|---|---|
| **主控 MCU** | ESP32-C3 (RISC-V 160MHz) | 8 MB Flash · **0 KB PSRAM (`CONFIG_SPIRAM=n`)** | 仅约 400 KB 片内 SRAM，禁止分配大音频缓存 |
| **音频编解码** | ES8311 | `I2C0`：`SCL=GPIO7`、`SDA=GPIO10`、`addr=0x18`<br>`I2S0`：`DOUT=GPIO2`、`WS=GPIO3`、`DIN=GPIO4`、`BCLK=GPIO5`、`MCLK=GPIO6` | 16 kHz / 16-bit / 单声道采集（MCLK=256×Fs） |
| **电量计** | CW2017 | `I2C0`：`addr=0x63`（与 ES8311 共用 `I2C0`） | 读取 `0x04/0x05` SOC 百分比与 `0x02/0x03` 电芯电压 |
| **显示屏** | ST7789P3 2.4" (240×320 RGB565) | `SPI2`：`CS=GPIO1`、`BL=GPIO21`（PWM 调光） | `DC/RST/MOSI/SCLK` 继承自官方 `FoloToy/ai-passport` BSP |
| **三键交互** | 电阻分压阶梯按键 | `GPIO0`（`ADC1_CH0`）：`OK` / `UP` / `DOWN` | 释放态 ~2.9–3.3V；`UP` ~0–50mV；`DOWN` ~300–414mV；`OK` ~605–823mV |
| **调试接口** | USB Serial / JTAG | `GPIO18` / `GPIO19`（硬件保留） | 用于烧录、日志监控与串口输出 |

> **关键总线约束**：`ES8311 (0x18)` 与 `CW2017 (0x63)` 共享同一条 `I2C0` 总线（`GPIO7 / GPIO10`）。若接入官方 `FoloToy/ai-passport` 或 `xiaozhi` BSP，请务必通过 `shared_i2c_bus` 复用已有总线句柄，切勿重复调用 `i2c_new_master_bus`。

---

## 2. 为什么 0 PSRAM 必须采用 120ms 微帧 + IMA-ADPCM 流式传输（< 40 KB 内存占用）

[`firmware/esp32/`](../firmware/esp32/) 面向带 8MB PSRAM 的 ESP32-S3，可在片外 PSRAM 中攒满 15 秒整段 PCM16（`16000 × 2 × 15 = 480 KB`）后走 HTTP 上传。但 **FoloToy AI Passport 没有 PSRAM**：ESP32-C3 启动 Wi-Fi STA、LWIP、FreeRTOS、HTTP/WebSocket 与 ST7789P3 驱动后，可用片内 SRAM 非常紧张，任何 `> 32 KB` 的环形缓冲都极易导致堆碎片化或分配失败（OOM）。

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
| `ws_rx_buf` + JSON 拼装缓冲 | WebSocket 回执解析与控制帧格式化 | `< 1.5 KB` |
| `esp_websocket_client` RX/TX 缓冲 | `CONFIG_WS_BUFFER_SIZE=2048` | `2,048 B` |
| FreeRTOS 任务栈 | `eb_audio` (3584 B) + `eb_ws_tx` (4096 B) | `7,680 B` |
| **音频推流链路合计** | **无任何 `> 32 KB` 大缓冲** | **~23.7 KB（< 40 KB）** |

---

## 3. 按键映射、屏幕状态回调与后端协议对齐

| 触发源 | 设备动作 / WebSocket 帧 | 服务端行为与响应 | 屏幕状态回调文本 |
|---|---|---|---|
| **电源键开机** | `POST /api/devices/register` (`vendor="esp32"`, `metadata={"board":"folotoy-ai-passport","codec":"es8311","psram_kb":0}`) | 在 Mac 端「设备」卡片展示设备、电量与在线状态 | `已完成 0 段` |
| **每 30s 定时** | 读取 CW2017 (`0x63`) SOC% → `POST /api/devices/{device_id}/heartbeat` | 更新 Mac 端电池百分比与心跳在线状态 | 刷新右上角电量显示 |
| **OK 键（开始）** | 连接 `WS /ws/ingest/stream` 并发送 `start`（`codec="adpcm"`, `chunk_sec=15`, `sync=true`），随后持续推送 `960 B` 二进制帧 | 服务端按 `chunk_sec` 自动切片并转写 | `录音中` |
| **UP 键（高光）** | 发送控制帧 `{"type": "highlight", "note": "passport_up_key"}` | 当前分片标记 `is_highlight=true`，返回 `{"ok": true, "event": "highlight_recorded"}` | 屏幕闪烁高光图标 |
| **DOWN 键（提交）** | 立即编码残余样本、重置 ADPCM 状态并发送 `{"type": "flush"}` | 立即提交当前分片到 SenseVoice ASR，返回 `{"ok": true, "event": "chunk_committed", "transcript": "..."}` | `Wi-Fi 同步中` → `已完成 N 段` |
| **OK 键（停止）** | 发送 `{"type": "stop"}` 并优雅断开 WebSocket | 提交尾段音频，写入 Obsidian Daily 与 NotebookLM | `已完成 N 段` |

---

## 4. 两种集成方式（独立烧录 / 嵌入官方 BSP）

### 方式 A：独立编译烧录 `firmware/folotoy-ai-passport/`（推荐快速验证）

要求已安装 **ESP-IDF v5.2+**（含 Component Manager）：

```bash
cd firmware/folotoy-ai-passport
idf.py set-target esp32c3
idf.py menuconfig
```

在 `Echooooo Configuration` 菜单中填写：
- `Wi-Fi SSID` / `Wi-Fi Password`（2.4GHz 与 Mac 同局域网）
- `Echooooo Server LAN IP`（Mac 端「设备 → 开发者接入」或「设置」面板展示的局域网 IP）
- `Echooooo Server Port`（默认 `8765`）
- `Optional Device Pairing Token`（若 Mac 端 `~/.config/echooooo/config.json` 或设置页配置了配对口令，填入一致字符串）

编译、烧录并查看串口日志：

```bash
idf.py build flash monitor
```

> **ADC 按键微调提示**：不同批次电阻公差可能导致 `GPIO0` 分压略有偏移。若按键偶发无响应，可在 `menuconfig` 或 `main/bsp_pins.h` 覆盖 `FOLOTOY_ADC_MV_UP_MAX` / `FOLOTOY_ADC_MV_DOWN_*` / `FOLOTOY_ADC_MV_OK_*` 阈值窗口。

### 方式 B：嵌入官方 `FoloToy/ai-passport` BSP 或 `xiaozhi-esp32`

如果您的 Passport 已运行官方 `FoloToy/ai-passport` 或 `xiaozhi` 工程（已初始化 `ST7789P3 + LVGL`、`I2C0` 和 `ES8311`），只需把 `echobean_streamer.h`、`echobean_streamer.c` 与 `bsp_pins.h` 作为组件加入工程：

1. **复用共享 I2C 总线与麦克风流水线**：初始化配置中设置 `init_audio_hw = false`，并将 BSP 已创建的 `i2c_master_bus_handle_t` 赋给 `cfg.shared_i2c_bus`（避免 `I2C0` 冲突）。
2. **喂入 PCM16**：在现有音频采集回调中将 16kHz 单声道 `int16_t` 样本传入 `echobean_streamer_push_pcm16(pcm, samples)`，流式组件会在内部完成 120ms 组帧与 4:1 IMA-ADPCM 编码。
3. **挂载屏幕回调**：实现 `status_cb` 回调并在 `lvgl_port_lock` 下更新 ST7789P3 状态栏文案（`"录音中"` / `"Wi-Fi 同步中"` / `"已完成 N 段"`）与 CW2017 电量图标。
4. **绑定物理三键**：在 BSP 按键回调中分别调用 `echobean_streamer_start()` / `stop()`（`OK`）、`echobean_streamer_send_highlight("passport_up_key")`（`UP`）与 `echobean_streamer_send_flush()`（`DOWN`）。

---

## 5. 无实体板端到端验证（`--mode folotoy`）

无需刷机或连接实体 FoloToy AI Passport，即可使用仓库自带模拟器在 Mac 上完整验证设备注册、CW2017 电量心跳、`120ms` 4:1 IMA-ADPCM 流式推流、`UP` 键高光与 `DOWN` 键 `flush` 中文转写全链路：

```bash
# 1. 先确保 Echooooo 后端或 Echooooo.app 已在 8765 端口运行
~/miniforge3/bin/python -m backend

# 2. 运行 FoloToy AI Passport 硬件模拟验收
python3 scripts/simulate_hardware.py --mode folotoy
```

预期验收输出要点：
- 注册设备 `sim-folotoy-passport-01`（`vendor="esp32"`, `metadata={"board": "folotoy-ai-passport", "codec": "es8311", "psram_kb": 0}`）
- 上报模拟 CW2017 电量心跳（`battery_pct=82`）
- 实时合成中文语音并按 `<= 120 ms`（`<= 960 B` IMA-ADPCM）微帧推送至 `WS /ws/ingest/stream`
- 中途发送 `{"type": "highlight", "note": "Passport UP 重点标记"}` 并断言服务端返回 `event="highlight_recorded"`
- 发送 `{"type": "flush"}` 并断言服务端返回 `ok=true`、`event="chunk_committed"`、`is_highlight=true` 且 `transcript` 包含非空中文转写文本
