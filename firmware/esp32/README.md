# Echooooo ESP32 Reference Firmware

PlatformIO and Arduino IDE compatible firmware for ESP32-S3 + INMP441, Seeed Studio XIAO ESP32S3 Sense (PDM), and generic ESP32 + INMP441 boards.

## Quick Build

```bash
cp include/config.example.h include/config.h
# Edit include/config.h with your Wi-Fi SSID/password and Mac LAN IP
pio run -e esp32s3_inmp441 -t upload
```

See [../../docs/ESP32_HARDWARE.md](../../docs/ESP32_HARDWARE.md) for the full BOM, GPIO wiring tables, Arduino IDE setup, and BLE Opus notes.
