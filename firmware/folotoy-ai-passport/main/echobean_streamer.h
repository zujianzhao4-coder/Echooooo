#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "bsp_pins.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Echooooo Streaming Client for FoloToy AI Passport (ESP32-C3, 0 PSRAM)
 *
 * Designed for internal-SRAM-only operation:
 *   - Frame size   : 120 ms @ 16 kHz mono (1920 samples = 3840 B PCM16)
 *   - ADPCM output : 4:1 headerless IMA-ADPCM (960 B / frame, low nibble first)
 *   - TX queue     : 8 slots x 964 B (~7.7 KB), zero large (>32 KB) buffers
 */

#define ECHOBEAN_STREAMER_FRAME_MS          FOLOTOY_AUDIO_FRAME_MS
#define ECHOBEAN_STREAMER_SAMPLE_RATE       FOLOTOY_AUDIO_SAMPLE_RATE
#define ECHOBEAN_STREAMER_CHANNELS          FOLOTOY_AUDIO_CHANNELS
#define ECHOBEAN_STREAMER_FRAME_SAMPLES     FOLOTOY_AUDIO_FRAME_SAMPLES
#define ECHOBEAN_STREAMER_PCM_FRAME_BYTES   FOLOTOY_PCM16_FRAME_BYTES
#define ECHOBEAN_STREAMER_ADPCM_FRAME_BYTES FOLOTOY_ADPCM_FRAME_BYTES
#define ECHOBEAN_STREAMER_QUEUE_SLOTS       8

typedef enum {
    ECHOBEAN_STATE_IDLE = 0,
    ECHOBEAN_STATE_CONNECTING = 1,
    ECHOBEAN_STATE_RECORDING = 2,
    ECHOBEAN_STATE_SYNCING = 3,
    ECHOBEAN_STATE_ERROR = 4,
    ECHOBEAN_STATE_OFFLINE_RECORDING = 5,
    ECHOBEAN_STATE_BLE_RECORDING = 6,
} echobean_stream_state_t;

typedef void (*echobean_status_cb_t)(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    int battery_pct,
    const char *status_text,
    void *user_ctx);

typedef void (*echobean_transcript_cb_t)(
    uint32_t committed_chunks,
    bool is_highlight,
    const char *transcript,
    void *user_ctx);

typedef void (*echobean_level_cb_t)(
    uint8_t level_pct,
    void *user_ctx);

typedef struct {
    int32_t predictor;
    int32_t step_index;
    bool has_pending_nibble;
    uint8_t pending_nibble;
} echobean_ima_adpcm_state_t;

typedef struct {
    const char *host;             /* Mac backend LAN IP, remote host, or "auto" / "" for mDNS */
    uint16_t port;                /* Default 8765 */
    bool use_tls;                 /* true for https:// / wss:// tunnel endpoints */
    const char *device_id;        /* e.g. "folotoy-passport-01" */
    const char *device_name;      /* e.g. "FoloToy AI Passport" */
    const char *firmware_version; /* e.g. "1.4.0" */
    const char *auth_token;       /* Optional X-Device-Token */
    uint16_t chunk_sec;           /* Auto-commit window in seconds (default 15) */
    bool use_adpcm;               /* true: 4:1 IMA-ADPCM (960B/frame); false: PCM16 */
    bool ble_only_mode;           /* true: skip WS TX queue allocation for 0-PSRAM BLE Phone Mode */
    bool init_audio_hw;           /* true: standalone I2C0+I2S0+ES8311 init; false: BSP feeds PCM */
    void *shared_i2c_bus;         /* Optional i2c_master_bus_handle_t shared with FoloToy BSP */
    echobean_status_cb_t status_cb;
    void *status_user_ctx;
    echobean_transcript_cb_t transcript_cb;
    void *transcript_user_ctx;
    echobean_level_cb_t level_cb;
    void *level_user_ctx;
} echobean_streamer_config_t;

/* Core lifecycle, WS streaming, offline flash recording & auto-drain API */
int echobean_streamer_init(const echobean_streamer_config_t *cfg);
int echobean_streamer_update_endpoint(const char *host, uint16_t port, const char *auth_token);
int echobean_streamer_update_endpoint_ex(
    const char *host,
    uint16_t port,
    bool use_tls,
    const char *auth_token);
int echobean_streamer_start(void);
int echobean_streamer_start_offline(void);
int echobean_streamer_start_ble_relay(void);
int echobean_streamer_stop(void);
int echobean_streamer_send_highlight(const char *note);
int echobean_streamer_send_flush(void);
bool echobean_streamer_is_recording(void);
bool echobean_streamer_is_offline_recording(void);
bool echobean_streamer_is_ble_recording(void);
uint32_t echobean_streamer_get_committed_count(void);
/* Upload oldest offline flash slot to /api/ingest/audio: 0=uploaded, 1=empty, <0=error */
int echobean_streamer_upload_offline_slot(int battery_pct);
/* Drain oldest offline flash slot over BLE Audio Stream: 0=sent, 1=empty, <0=error */
int echobean_streamer_drain_offline_slot_ble(void);
void echobean_streamer_request_ble_drain_abort(void);
void echobean_streamer_deinit(void);

/* Feed 16kHz mono PCM16 directly when sharing FoloToy/ai-passport or xiaozhi audio pipeline */
int echobean_streamer_push_pcm16(const int16_t *samples, size_t sample_count);

/* Device registry & periodic CW2017 battery telemetry */
int echobean_streamer_register_device(int battery_pct);
int echobean_streamer_send_heartbeat(int battery_pct);

/* CW2017 I2C fuel gauge helper (address 0x63 on I2C0; pass NULL to use internal handle) */
int echobean_cw2017_read_soc(void *i2c_bus_handle, int *out_soc_pct, float *out_vcell_mv);

/* Portable pure-C DSP, CW2017 decoding, ADC mapping, and protocol helpers */
void echobean_ima_adpcm_reset(echobean_ima_adpcm_state_t *state);
size_t echobean_ima_adpcm_encode(
    echobean_ima_adpcm_state_t *state,
    const int16_t *pcm,
    size_t sample_count,
    uint8_t *out_adpcm,
    size_t out_capacity);

/* Decode IMA-ADPCM bytes into PCM16 (out_pcm may be NULL to only advance state) */
size_t echobean_ima_adpcm_decode(
    echobean_ima_adpcm_state_t *state,
    const uint8_t *adpcm,
    size_t adpcm_len,
    int16_t *out_pcm,
    size_t out_pcm_cap);

int echobean_cw2017_soc_from_regs(uint8_t soc_int, uint8_t soc_dec);
float echobean_cw2017_vcell_mv_from_regs(uint8_t msb, uint8_t lsb);
folotoy_key_t echobean_adc_mv_to_key(int millivolts);
uint8_t echobean_compute_audio_level_pct(const int16_t *pcm, size_t sample_count);

int echobean_format_status_text(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    char *buf,
    size_t buf_size);

int echobean_build_endpoint_url(
    char *buf,
    size_t buf_size,
    const char *scheme,
    const char *host,
    uint16_t port,
    const char *path);

int echobean_parse_chunk_committed_json(
    const char *json,
    char *out_transcript,
    size_t out_cap,
    bool *out_is_highlight);

int echobean_build_start_frame_json(
    char *buf,
    size_t buf_size,
    const echobean_streamer_config_t *cfg,
    const char *session_id,
    int battery_pct);

int echobean_build_highlight_frame_json(char *buf, size_t buf_size, const char *note);

int echobean_build_register_json(
    char *buf,
    size_t buf_size,
    const echobean_streamer_config_t *cfg,
    int battery_pct,
    const char *ip_addr);

int echobean_build_heartbeat_json(
    char *buf,
    size_t buf_size,
    const echobean_streamer_config_t *cfg,
    int battery_pct,
    const char *ip_addr);

#ifdef __cplusplus
}
#endif
