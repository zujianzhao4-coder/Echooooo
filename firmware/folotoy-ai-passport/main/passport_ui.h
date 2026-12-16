#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "echobean_blufi.h"
#include "echobean_streamer.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Ergonomic ST7789P3 240x320 LVGL 9 UI for FoloToy AI Passport (0 PSRAM safe)
 *
 * Design highlights:
 *   - 30px rounded-glass safe margins (#050812 outer bezel blend)
 *   - Built-in OFL Source Han Sans SC 16 CJK + Montserrat 14/20/28 typography
 *   - Live 5-bar Echooooo acoustic waveform driven by real ES8311 mic level
 *   - Graphical battery capsule + live connection status indicator
 *   - Dynamic 3-key ergonomic action dock matching the 3 physical buttons
 *   - Highlight amber border pulse with auto-recovery via passport_ui_tick()
 */

int passport_ui_init(void);
void passport_ui_set_brightness(uint8_t percent);

void passport_ui_set_status(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    int battery_pct,
    const char *status_text);

void passport_ui_set_battery(int battery_pct);

void passport_ui_set_network(
    const char *wifi_ssid,
    const char *mac_host,
    uint16_t port,
    bool mdns_scanning);

void passport_ui_set_ble_mode(
    bool enabled,
    bool phone_connected,
    bool audio_subscribed);

void passport_ui_set_recording_elapsed(uint32_t elapsed_sec);
void passport_ui_set_audio_level(uint8_t level_pct);
void passport_ui_set_offline_pending(size_t pending_count);
void passport_ui_flash_highlight(void);
void passport_ui_show_toast(const char *msg, uint32_t accent_hex, uint32_t duration_ms);
void passport_ui_tick(int64_t now_ms);

void passport_ui_set_last_segment(
    uint32_t seg_num,
    bool is_highlight,
    const char *transcript);

typedef enum {
    PASSPORT_SETUP_OPT_USB = 0,
    PASSPORT_SETUP_OPT_BLUFI = 1,
    PASSPORT_SETUP_OPT_SOFTAP = 2,
    PASSPORT_SETUP_OPT_BLE_PHONE = 3,
} passport_setup_option_t;

void passport_ui_show_setup_easy(const char *blufi_name);
void passport_ui_set_setup_selection(passport_setup_option_t opt);
void passport_ui_set_setup_usb_status(bool saved, const char *line1, const char *line2);
void passport_ui_set_blufi_state(echobean_blufi_state_t state, const char *detail);
void passport_ui_show_setup_ap(const char *ap_ssid, const char *portal_url);

/* Pure-C helper ensuring safe single-line segment summary text */
void passport_ui_format_transcript_ascii(
    uint32_t seg_num,
    bool is_highlight,
    const char *transcript,
    char *out,
    size_t out_size);

#ifdef __cplusplus
}
#endif
