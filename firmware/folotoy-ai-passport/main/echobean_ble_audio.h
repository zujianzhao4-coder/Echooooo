#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "echobean_streamer.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Echooooo Outdoor BLE 5.0 Direct Audio Relay GATT Server (0-PSRAM safe)
 *
 * Shared GATT Contract (matches iPhone PassportBLERelayManager.swift byte-for-byte):
 *   - Advertised Name : "Echooooo-Passport" (in Scan Response; 128-bit Service UUID in ADV_IND)
 *   - Service UUID    : E0B00001-5E4C-4F54-9B7A-EC4000000001
 *   - Audio Stream    : E0B00002-5E4C-4F54-9B7A-EC4000000001 (READ | NOTIFY)
 *   - Control         : E0B00003-5E4C-4F54-9B7A-EC4000000001 (WRITE | WRITE_NO_RSP)
 *   - Telemetry       : E0B00004-5E4C-4F54-9B7A-EC4000000001 (READ | NOTIFY)
 *
 * Audio Stream Packet Layout (byte-exact):
 *   - Byte 0     : uint8_t  pkt_type (0x01=Audio, 0x02=SessionStart, 0x03=SessionEnd, 0x04=Highlight)
 *   - Byte 1..2  : uint16_t seq (little-endian)
 *   - Byte 3     : uint8_t  flags (bit 0 = highlight active, bit 1 = IMA-ADPCM 16kHz mono 4-bit)
 *   - Byte 4..N  : payload:
 *       * 0x01: 4-byte IMA-ADPCM state header [int16_t pred_le, uint8_t step_idx, uint8_t reserved=0]
 *               followed by encoded ADPCM bytes (default 160 B = 320 samples = 20ms @ 16kHz -> 168 B total)
 *       * 0x02: UTF-8 JSON {"sr":16000,"codec":"adpcm","fw":"1.5.0"}
 *       * 0x03: UTF-8 JSON {"hl":0|1,"bytes":N,"dur_ms":M}
 *       * 0x04: empty or optional UTF-8 metadata
 */

#define ECHOBEAN_BLE_AUDIO_DEVICE_NAME      "Echooooo-Passport"
#define ECHOBEAN_BLE_AUDIO_PREFERRED_MTU    247U

/* Packet types */
#define ECHOBEAN_BLE_PKT_AUDIO_FRAME        0x01U
#define ECHOBEAN_BLE_PKT_SESSION_START      0x02U
#define ECHOBEAN_BLE_PKT_SESSION_END        0x03U
#define ECHOBEAN_BLE_PKT_HIGHLIGHT          0x04U

/* Packet flags */
#define ECHOBEAN_BLE_FLAG_HIGHLIGHT         0x01U
#define ECHOBEAN_BLE_FLAG_ADPCM_16K         0x02U

/* Self-decoding 20ms audio frame geometry (50 notify/s = 8.4 KB/s) */
#define ECHOBEAN_BLE_PKT_HEADER_BYTES       4U
#define ECHOBEAN_BLE_ADPCM_HEADER_BYTES     4U
#define ECHOBEAN_BLE_AUDIO_FRAME_SAMPLES    320U
#define ECHOBEAN_BLE_AUDIO_ADPCM_BYTES      160U
#define ECHOBEAN_BLE_AUDIO_PKT_BYTES        (ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES + ECHOBEAN_BLE_AUDIO_ADPCM_BYTES)
#define ECHOBEAN_BLE_MAX_PKT_BYTES          244U
#define ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES 768U
#define ECHOBEAN_BLE_CTRL_REASM_TIMEOUT_MS  5000U

typedef struct {
    char buf[ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES + 1U];
    size_t len;
    int64_t last_chunk_ms;
    int brace_depth;
    bool in_string;
    bool escape_next;
    bool started_object;
} echobean_ble_ctrl_reasm_t;

typedef enum {
    ECHOBEAN_BLE_CMD_UNKNOWN = 0,
    ECHOBEAN_BLE_CMD_START = 1,
    ECHOBEAN_BLE_CMD_STOP = 2,
    ECHOBEAN_BLE_CMD_HIGHLIGHT = 3,
    ECHOBEAN_BLE_CMD_STATUS = 4,
    ECHOBEAN_BLE_CMD_WIFI_MODE = 5,
    ECHOBEAN_BLE_CMD_DRAIN = 6,
    ECHOBEAN_BLE_CMD_SET_CONFIG = 7,
} echobean_ble_ctrl_cmd_t;

typedef enum {
    ECHOBEAN_BLE_STATE_STOPPED = 0,
    ECHOBEAN_BLE_STATE_ADVERTISING = 1,
    ECHOBEAN_BLE_STATE_CONNECTED = 2,
    ECHOBEAN_BLE_STATE_SUBSCRIBED = 3,
} echobean_ble_state_t;

typedef void (*echobean_ble_state_cb_t)(
    echobean_ble_state_t state,
    uint16_t mtu,
    void *user_ctx);

typedef void (*echobean_ble_ctrl_cb_t)(
    echobean_ble_ctrl_cmd_t cmd,
    void *user_ctx);

/* ============================================================================
 * Portable Pure-C Packet Framing & Control Command Parsing (host-testable)
 * ============================================================================ */

/**
 * Pack a self-decoding 0x01 IMA-ADPCM audio frame packet.
 * Captures (state->predictor, state->step_index) BEFORE encoding pcm[0..sample_count-1].
 * sample_count must be > 0 and even; out_cap must be >= 8 + sample_count / 2.
 * Returns total packet byte length (> 0) or 0 on invalid arguments.
 */
size_t echobean_ble_pack_audio_frame(
    echobean_ima_adpcm_state_t *state,
    uint16_t seq,
    bool is_highlight,
    const int16_t *pcm,
    size_t sample_count,
    uint8_t *out_pkt,
    size_t out_cap);

/**
 * Pack a self-decoding 0x01 audio frame from already-encoded IMA-ADPCM bytes and
 * the known predictor/step_index state at the start of those bytes (used to drain
 * 5MB Flash offline slots over BLE).
 */
size_t echobean_ble_pack_preencoded_audio_frame(
    int16_t predictor,
    uint8_t step_index,
    uint16_t seq,
    bool is_highlight,
    const uint8_t *adpcm_data,
    size_t adpcm_len,
    uint8_t *out_pkt,
    size_t out_cap);

/**
 * Decode a self-decoding 0x01 BLE audio packet back into PCM16 samples.
 * Returns number of decoded PCM16 samples, or 0 on malformed packet.
 */
size_t echobean_ble_decode_audio_frame(
    const uint8_t *pkt,
    size_t pkt_len,
    uint16_t *out_seq,
    uint8_t *out_flags,
    int16_t *out_pcm,
    size_t out_pcm_cap);

/**
 * Pack a 0x02 (Session Start), 0x03 (Session End), or 0x04 (Highlight) control packet.
 * Returns total packet byte length (> 0) or 0 on invalid arguments.
 */
size_t echobean_ble_pack_control_pkt(
    uint8_t pkt_type,
    uint16_t seq,
    uint8_t flags,
    const uint8_t *payload,
    size_t payload_len,
    uint8_t *out_pkt,
    size_t out_cap);

/**
 * Parse a short UTF-8 JSON command written by iPhone to the Control characteristic:
 *   {"cmd":"start"} | {"cmd":"stop"} | {"cmd":"highlight"} | {"cmd":"status"}
 */
echobean_ble_ctrl_cmd_t echobean_ble_parse_control_cmd(const char *data, size_t len);

/* Reset / feed multi-packet BLE Control JSON reassembly (up to 768 B, timeout/overflow reset) */
void echobean_ble_ctrl_reasm_reset(echobean_ble_ctrl_reasm_t *r);
int echobean_ble_ctrl_reasm_feed(
    echobean_ble_ctrl_reasm_t *r,
    const char *chunk,
    size_t chunk_len,
    int64_t now_ms,
    char *out_json,
    size_t out_cap,
    size_t *out_len);

/* JSON payload helpers matching the shared iPhone contract */
int echobean_ble_build_session_start_json(char *buf, size_t buf_size, const char *fw_ver);
int echobean_ble_build_offline_start_json(
    char *buf,
    size_t buf_size,
    const char *fw_ver,
    uint32_t seq,
    uint32_t crc32);
int echobean_ble_build_session_end_json(
    char *buf,
    size_t buf_size,
    bool is_highlight,
    uint32_t bytes_sent,
    uint32_t dur_ms);
int echobean_ble_build_session_end_aborted_json(char *buf, size_t buf_size);
int echobean_ble_build_telemetry_json(
    char *buf,
    size_t buf_size,
    int battery_pct,
    bool is_recording,
    size_t offline_pending,
    const char *fw_ver);

/* ============================================================================
 * ESP-IDF NimBLE GATT Server API (call ONLY when Wi-Fi is NOT running!)
 * ============================================================================ */

int echobean_ble_audio_start(
    const char *fw_version,
    echobean_ble_state_cb_t state_cb,
    echobean_ble_ctrl_cb_t ctrl_cb,
    void *user_ctx);

void echobean_ble_audio_stop(void);
bool echobean_ble_audio_is_connected(void);
bool echobean_ble_audio_is_subscribed(void);
uint16_t echobean_ble_audio_get_mtu(void);
size_t echobean_ble_audio_max_notify_len(void);

/* Send a notification packet on the Audio Stream characteristic (0=ok, <0=err) */
int echobean_ble_audio_send_packet(const uint8_t *pkt, size_t len, int max_retries);

/* Update cached telemetry JSON and notify iPhone if subscribed to Telemetry char */
int echobean_ble_audio_update_telemetry(int battery_pct, bool is_recording, size_t offline_pending);

/* Consume a pending {"cmd":"set_config",...} payload received over BLE Control */
bool echobean_ble_audio_consume_pending_config_json(char *out_buf, size_t out_size);

#ifdef __cplusplus
}
#endif
