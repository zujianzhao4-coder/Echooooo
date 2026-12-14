# Echooooo Firmware — FoloToy AI Passport (ESP32-C3, 0 PSRAM)

ESP-IDF component and reference application adapting **FoloToy AI Passport** (`ESP32-C3`, `8MB Flash`, **NO PSRAM**) for real-time Echooooo audio capture and knowledge-base ingestion.

## Hardware Specifications

| Subsystem | Chip / Interface | Exact Pins / Address |
|---|---|---|
| MCU | ESP32-C3 (RISC-V 160MHz) | 8MB Flash, **0 KB PSRAM (`CONFIG_SPIRAM=n`)** |
| Audio Codec | ES8311 | `I2C0` (`SCL=GPIO7`, `SDA=GPIO10`, `addr=0x18`) + `I2S0` (`DOUT=GPIO2`, `WS=GPIO3`, `DIN=GPIO4`, `BCLK=GPIO5`, `MCLK=GPIO6`) |
| Fuel Gauge | CW2017 | `I2C0` (`addr=0x63`) |
| Display | ST7789P3 2.4" (240x320) | `SPI2` (`CS=GPIO1`, `BL=GPIO21`) |
| 3-Key Buttons | Resistor Ladder on `ADC1_CH0` | `GPIO0` (`OK` start/stop, `UP` highlight, `DOWN` flush) |

## Zero-PSRAM Memory Architecture (<40 KB Streaming Footprint)

Unlike `firmware/esp32/` (which buffers 15s PCM chunks in ESP32-S3 PSRAM), this firmware allocates **no large ring buffers (>32 KB)** in internal SRAM:

- Reads **120ms** frames (`16kHz * 16bit * 0.12s = 3,840 B` PCM16)
- Encodes inline to **4:1 headerless IMA-ADPCM** (`960 B` per 120ms frame)
- Streams immediately via a bounded 8-slot TX queue (`7.7 KB`) over `WS /ws/ingest/stream`
- Resets IMA-ADPCM predictor state cleanly on `chunk_sec` (`15s = 125 frames`) and `flush` / `stop` boundaries to match `backend/transcriber.py`

## Quick Build (ESP-IDF v5.2+)

```bash
cd firmware/folotoy-ai-passport
idf.py set-target esp32c3
idf.py menuconfig   # Configure Wi-Fi SSID/Password and Echooooo Mac LAN IP under "Echooooo Configuration"
idf.py build flash monitor
```

See [../../docs/FOLOTOY_AI_PASSPORT.md](../../docs/FOLOTOY_AI_PASSPORT.md) for the full pinout, BSP/`xiaozhi` integration guide, and simulator verification (`python3 scripts/simulate_hardware.py --mode folotoy`).
