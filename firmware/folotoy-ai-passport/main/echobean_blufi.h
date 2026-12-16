#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "echobean_provisioning.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * FoloToy AI Passport Official BLUFI Provisioning (NimBLE + DHM/AES security)
 *
 * Compatible with the official WeChat mini-program:
 *   「蓝牙配网-FoloToy AI PASSPORT」 (and Espressif EspBlufi apps)
 * Broadcasts BLE name "BLUFI_FoloPassport" (required "BLUFI" prefix).
 */
#define ECHOBEAN_BLUFI_DEVICE_NAME "BLUFI_FoloPassport"

typedef enum {
    ECHOBEAN_BLUFI_STATE_IDLE = 0,
    ECHOBEAN_BLUFI_STATE_ADVERTISING = 1,
    ECHOBEAN_BLUFI_STATE_BLE_CONNECTED = 2,
    ECHOBEAN_BLUFI_STATE_WIFI_CONNECTING = 3,
    ECHOBEAN_BLUFI_STATE_WIFI_CONNECTED = 4,
    ECHOBEAN_BLUFI_STATE_WIFI_FAILED = 5,
    ECHOBEAN_BLUFI_STATE_ERROR = 6,
} echobean_blufi_state_t;

typedef void (*echobean_blufi_state_cb_t)(
    echobean_blufi_state_t state,
    const char *detail,
    void *user_ctx);

/**
 * Start NimBLE BLUFI provisioning + Wi-Fi STA for scan/connect verification.
 * When the phone sends valid Wi-Fi credentials and STA obtains an IP,
 * credentials are persisted to NVS (echobean_cfg) with mDNS auto-discovery
 * preserved and the device schedules a clean reboot (releasing all BLE SRAM
 * on the next boot).
 */
int echobean_blufi_start(
    const echobean_prov_config_t *base_cfg,
    echobean_blufi_state_cb_t state_cb,
    void *user_ctx);

/**
 * Stop NimBLE BLUFI cleanly (e.g. before switching to SoftAP fallback mode).
 */
void echobean_blufi_stop(void);

/**
 * Release BLE controller + host BSS/DRAM back to heap on normal Wi-Fi boot
 * (0-PSRAM ESP32-C3 optimization; cannot be undone until next reboot).
 */
void echobean_blufi_release_bt_mem(void);

/* Pure-C helper (host-testable): merge BLUFI Wi-Fi creds into existing config */
void echobean_blufi_merge_wifi_creds(
    const echobean_prov_config_t *base_cfg,
    const char *ssid,
    const char *password,
    echobean_prov_config_t *out_cfg);

#ifdef __cplusplus
}
#endif
