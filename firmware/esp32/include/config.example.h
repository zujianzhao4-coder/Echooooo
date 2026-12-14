#pragma once

/**
 * EchoBean ESP32 Firmware Configuration Template
 *
 * Copy this file to `include/config.h` (gitignored) and fill in your local
 * Wi-Fi credentials and Mac EchoBean server IP before flashing.
 * NEVER commit real Wi-Fi passwords or pairing tokens!
 */

#ifndef WIFI_SSID
#define WIFI_SSID "YOUR_WIFI_SSID"
#endif

#ifndef WIFI_PASS
#define WIFI_PASS "YOUR_WIFI_PASSWORD"
#endif

// LAN IP of the Mac running EchoBean (check EchoBean Mac -> Connect & Pair)
#ifndef ECHOBEAN_HOST
#define ECHOBEAN_HOST "192.168.1.100"
#endif

#ifndef ECHOBEAN_PORT
#define ECHOBEAN_PORT 8765
#endif

// Unique device identifier & friendly name shown in EchoBean device registry
#ifndef ECHOBEAN_DEVICE_ID
#define ECHOBEAN_DEVICE_ID "esp32-s3-desk01"
#endif

#ifndef ECHOBEAN_DEVICE_NAME
#define ECHOBEAN_DEVICE_NAME "EchoBean Desk Node"
#endif

// Optional pairing token matching `pairing_token` in EchoBean Mac Settings
// Leave empty ("") if LAN pairing token is disabled.
#ifndef ECHOBEAN_DEVICE_TOKEN
#define ECHOBEAN_DEVICE_TOKEN ""
#endif

// Firmware version reported during /api/devices/register
#ifndef ECHOBEAN_FIRMWARE_VERSION
#define ECHOBEAN_FIRMWARE_VERSION "1.0.0"
#endif

// Lightweight int16 RMS silence gate (0..32767).
// Quiet rooms typically measure 40..120; speech typically measures 300..3000+.
#ifndef VAD_RMS_THRESHOLD
#define VAD_RMS_THRESHOLD 220
#endif

// Target voiced chunk duration in seconds (recommended 10..30s).
// Note: non-PSRAM ESP32 boards automatically cap chunk duration to fit DRAM.
#ifndef CHUNK_SEC
#define CHUNK_SEC 15
#endif

// Periodic device heartbeat interval in seconds
#ifndef HEARTBEAT_INTERVAL_SEC
#define HEARTBEAT_INTERVAL_SEC 30
#endif
