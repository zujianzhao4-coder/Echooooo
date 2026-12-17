#pragma once

/**
 * Echooooo DIY ESP32 Firmware Configuration Template
 *
 * Zero-config options:
 *   1. Recommended (Zero-USB): Flash firmware and connect to SoftAP
 *      `Echooooo-ESP32-<last4hex>` @ http://192.168.4.1 from iPhone/Mac browser.
 *   2. Or plug USB-C into Mac running Echooooo.app for 1-click USB Serial
 *      provisioning (ECHOBEAN_INFO / ECHOBEAN_PROV, 115200 8N1).
 *   3. Or copy this file to `include/config.h` (gitignored) and fill in your
 *      local Wi-Fi credentials before flashing.
 * NEVER commit real Wi-Fi passwords or pairing tokens!
 */

// Primary 2.4GHz Wi-Fi (e.g. home / office router)
#ifndef WIFI_SSID
#define WIFI_SSID "YOUR_WIFI_SSID"
#endif

#ifndef WIFI_PASS
#define WIFI_PASS "YOUR_WIFI_PASSWORD"
#endif

// Optional Backup 2.4GHz Wi-Fi (e.g. phone hotspot when on the go)
// Leave empty ("") if you only use one Wi-Fi network.
#ifndef WIFI_BACKUP_SSID
#define WIFI_BACKUP_SSID ""
#endif

#ifndef WIFI_BACKUP_PASS
#define WIFI_BACKUP_PASS ""
#endif

// Mac Echooooo server host:
//   - "auto" (recommended): automatically discover Mac via Bonjour/mDNS (_echobean._tcp)
//   - Explicit LAN IP (e.g. "192.168.1.100") or remote HTTPS/Tailscale Funnel URL
//     (e.g. "https://my-mac.tail12345.ts.net")
//   - Can also be provisioned anytime via SoftAP portal or USB Serial (namespace "echobean_cfg")
#ifndef ECHOBEAN_HOST
#define ECHOBEAN_HOST "auto"
#endif

#ifndef ECHOBEAN_PORT
#define ECHOBEAN_PORT 8765
#endif

// Unique device identifier & friendly name shown in Echooooo device registry.
// Leave ECHOBEAN_DEVICE_ID empty ("") to auto-derive unique `esp32-<last6hex>` from eFuse MAC.
#ifndef ECHOBEAN_DEVICE_ID
#define ECHOBEAN_DEVICE_ID ""
#endif

#ifndef ECHOBEAN_DEVICE_NAME
#define ECHOBEAN_DEVICE_NAME "Echooooo DIY 随身豆"
#endif

// Optional pairing token matching `pairing_token` in Echooooo Mac Settings
// Leave empty ("") if LAN pairing token is disabled.
#ifndef ECHOBEAN_DEVICE_TOKEN
#define ECHOBEAN_DEVICE_TOKEN ""
#endif

// Firmware version reported during /api/devices/register & ECHOBEAN_INFO_ACK
#ifndef ECHOBEAN_FIRMWARE_VERSION
#define ECHOBEAN_FIRMWARE_VERSION "1.6.0"
#endif

// Hacker Capture Mode (can also be toggled anytime by DOUBLE-CLICKING the button,
// and persisted in NVS):
//   0 = Hands-Free Energy VAD Auto-Record (records when you speak, slices on silence)
//   1 = Push/Toggle Record (single-click to start/stop; long-press to highlight)
#ifndef ECHOBEAN_DEFAULT_CAPTURE_MODE
#define ECHOBEAN_DEFAULT_CAPTURE_MODE 0
#endif

// Lightweight int16 RMS silence gate (0..32767) for Hands-Free VAD mode.
// Quiet rooms typically measure 40..120; speech typically measures 300..3000+.
#ifndef VAD_RMS_THRESHOLD
#define VAD_RMS_THRESHOLD 220
#endif

// Trailing silence duration (ms) before Hands-Free VAD auto-slices & uploads a phrase.
#ifndef VAD_SILENCE_SLICE_MS
#define VAD_SILENCE_SLICE_MS 1800
#endif

// Maximum chunk duration in seconds (recommended 10..20s).
// Note: non-PSRAM boards (ESP32-C3 SuperMini / Atom Echo / WROOM-32) automatically
// cap chunk duration to fit safely inside DRAM while preserving Wi-Fi/HTTP headroom.
#ifndef CHUNK_SEC
#define CHUNK_SEC 15
#endif

// Periodic device heartbeat interval in seconds
#ifndef HEARTBEAT_INTERVAL_SEC
#define HEARTBEAT_INTERVAL_SEC 30
#endif
