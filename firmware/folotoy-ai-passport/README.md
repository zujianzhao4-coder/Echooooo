# Echooooo Firmware — FoloToy AI Passport (ESP32-C3, 0 PSRAM)

Production-ready, zero-recompile community ESP-IDF firmware and reusable component adapting **FoloToy AI Passport** (`ESP32-C3`, `8MB Flash`, **0 PSRAM**, **ESP-IDF v5.5.3**) for real-time Echooooo audio capture, mDNS Mac auto-discovery, and knowledge-base ingestion.

## Hardware Specifications

| Subsystem | Chip / Interface | Exact Pins / Address |
|---|---|---|
| MCU | ESP32-C3 (RISC-V 160MHz) | 8MB Flash (`partitions.csv`), **0 KB PSRAM (`CONFIG_SPIRAM=n`)** |
| Audio Codec | ES8311 | `I2C0` (`SCL=GPIO7`, `SDA=GPIO10`, `addr=0x18`) + `I2S0` (`DOUT=GPIO2`, `WS=GPIO3`, `DIN=GPIO4`, `BCLK=GPIO5`, `MCLK=GPIO6`) |
| Fuel Gauge | CW2017 | `I2C0` (`addr=0x63`) |
| Display | ST7789P3 2.4" (240x320) | `SPI2_HOST` (`MOSI=GPIO9`, `SCLK=GPIO8`, `CS=GPIO1`, `DC=GPIO20`, `RST=-1`, `BL=GPIO21`, `80MHz`, mode 0, `invert_color=1`) |
| 3-Key Buttons | Resistor Ladder on `ADC1_CH0` | `GPIO0` continuous bands: `UP` `0..150 mV`, `DOWN` `151..447 mV`, `OK` `448..1900 mV`, `RELEASED` `>=1900 mV` |
| Console | USB Serial/JTAG | `GPIO18` / `GPIO19` (`CONFIG_ESP_CONSOLE_USB_SERIAL_JTAG=y`) |

## Zero-Recompile Out-of-the-Box Setup

Default `Kconfig` ships with `CONFIG_ECHOBEAN_WIFI_SSID=""` and `CONFIG_ECHOBEAN_SERVER_HOST="auto"`:

1. **SoftAP Captive Portal**: On first boot (or whenever you hold `DOWN` > 1.2s at boot or while idle), the Passport opens AP **`Echooooo-Passport`** (`http://192.168.4.1`) with captive-portal redirect.
2. **NVS Persistence**: Enter your 2.4GHz Wi-Fi SSID/Password, leave Mac LAN IP blank (`auto`) to auto-discover Echooooo Mac via **mDNS `_echobean._tcp.local`**, optionally set your Pairing Token, and click **Save & Connect**. Settings persist in NVS namespace `echobean_cfg`.
3. **ST7789P3 LVGL 9 UI**: Dark `#060A14` theme with `20px` rounded-corner safe inset, ASCII + `LV_SYMBOL_*` icons (zero missing glyphs), live `REC mm:ss` timer, `STAR *` highlight flash, CW2017 `BAT %`, Wi-Fi/Mac IP status, and latest segment summary.

## Zero-PSRAM Memory Architecture (<40 KB Audio Streaming Footprint)

Unlike `firmware/esp32/` (which buffers 15s PCM chunks in ESP32-S3 PSRAM), this firmware allocates **no large ring buffers (>32 KB)** in internal SRAM:

- Reads **120ms** frames (`16kHz * 16bit * 0.12s = 3,840 B` PCM16)
- Encodes inline to **4:1 headerless IMA-ADPCM** (`960 B` per 120ms frame)
- Streams immediately via a bounded 8-slot TX queue (`7.7 KB`) over `WS /ws/ingest/stream`
- Resets IMA-ADPCM predictor state cleanly on `chunk_sec` (`15s = 125 frames`) and `flush` / `stop` boundaries to match `backend/transcriber.py`
- Display uses single DMA LVGL draw buffer (`240 x 20 x 2 B = 9.6 KB`, `swap_bytes = true`)

## Build & Flash (ESP-IDF v5.5.3)

```bash
cd firmware/folotoy-ai-passport
idf.py set-target esp32c3
idf.py build flash monitor
```

## Host C Unit Tests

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

See [../../docs/FOLOTOY_AI_PASSPORT.md](../../docs/FOLOTOY_AI_PASSPORT.md) for the full pinout, SoftAP + mDNS architecture, BSP/`xiaozhi` integration guide, and simulator verification (`python3 scripts/simulate_hardware.py --mode folotoy`).
