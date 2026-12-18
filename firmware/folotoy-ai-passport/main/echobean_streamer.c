#include "echobean_streamer.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef ESP_PLATFORM
#include "freertos/FreeRTOS.h"
#include "freertos/event_groups.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#include "driver/i2c_master.h"
#include "driver/i2s_std.h"
#include "esp_codec_dev.h"
#include "esp_codec_dev_defaults.h"
#include "es8311_codec.h"
#ifdef CONFIG_MBEDTLS_CERTIFICATE_BUNDLE
#include "esp_crt_bundle.h"
#endif
#include "esp_err.h"
#include "esp_http_client.h"
#include "esp_log.h"
#include "esp_mac.h"
#include "esp_netif.h"
#include "esp_timer.h"
#include "esp_websocket_client.h"

#include "echobean_ble_audio.h"
#include "echobean_offline_store.h"
#endif

/* ============================================================================
 * Portable Pure-C Helpers (IMA-ADPCM 4:1, CW2017 math, ADC ladder, JSON)
 * Matches backend/transcriber.py::_decode_raw_ima_adpcm_to_pcm16 bit-for-bit.
 * ============================================================================ */

static const int8_t k_ima_index_table[16] = {
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8,
};

static const int16_t k_ima_step_table[89] = {
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
    34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
    157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
    724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
    3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
};

void echobean_ima_adpcm_reset(echobean_ima_adpcm_state_t *state)
{
    if (!state) {
        return;
    }
    state->predictor = 0;
    state->step_index = 0;
    state->has_pending_nibble = false;
    state->pending_nibble = 0;
}

size_t echobean_ima_adpcm_encode(
    echobean_ima_adpcm_state_t *state,
    const int16_t *pcm,
    size_t sample_count,
    uint8_t *out_adpcm,
    size_t out_capacity)
{
    if (!state || !pcm || !out_adpcm || sample_count == 0 || out_capacity == 0) {
        return 0;
    }

    size_t out_bytes = 0;
    for (size_t i = 0; i < sample_count; ++i) {
        int32_t step = k_ima_step_table[state->step_index];
        int32_t diff = (int32_t)pcm[i] - state->predictor;
        uint8_t nibble = 0;
        if (diff < 0) {
            nibble = 8;
            diff = -diff;
        }

        int32_t temp_step = step;
        if (diff >= temp_step) {
            nibble |= 4;
            diff -= temp_step;
        }
        temp_step >>= 1;
        if (diff >= temp_step) {
            nibble |= 2;
            diff -= temp_step;
        }
        temp_step >>= 1;
        if (diff >= temp_step) {
            nibble |= 1;
        }

        int32_t delta = step >> 3;
        if (nibble & 4) {
            delta += step;
        }
        if (nibble & 2) {
            delta += step >> 1;
        }
        if (nibble & 1) {
            delta += step >> 2;
        }

        state->predictor = (nibble & 8) ? (state->predictor - delta) : (state->predictor + delta);
        if (state->predictor > 32767) {
            state->predictor = 32767;
        } else if (state->predictor < -32768) {
            state->predictor = -32768;
        }

        state->step_index += k_ima_index_table[nibble];
        if (state->step_index < 0) {
            state->step_index = 0;
        } else if (state->step_index > 88) {
            state->step_index = 88;
        }

        if (!state->has_pending_nibble) {
            state->pending_nibble = (uint8_t)(nibble & 0x0F);
            state->has_pending_nibble = true;
        } else {
            if (out_bytes >= out_capacity) {
                break;
            }
            out_adpcm[out_bytes++] = (uint8_t)(state->pending_nibble | ((nibble & 0x0F) << 4));
            state->has_pending_nibble = false;
        }
    }
    return out_bytes;
}

static int16_t ima_adpcm_decode_nibble(echobean_ima_adpcm_state_t *state, uint8_t nibble)
{
    int32_t step = k_ima_step_table[state->step_index];
    int32_t delta = step >> 3;
    if (nibble & 4U) {
        delta += step;
    }
    if (nibble & 2U) {
        delta += step >> 1;
    }
    if (nibble & 1U) {
        delta += step >> 2;
    }
    state->predictor = (nibble & 8U) ? (state->predictor - delta) : (state->predictor + delta);
    if (state->predictor > 32767) {
        state->predictor = 32767;
    } else if (state->predictor < -32768) {
        state->predictor = -32768;
    }
    state->step_index += k_ima_index_table[nibble & 0x0FU];
    if (state->step_index < 0) {
        state->step_index = 0;
    } else if (state->step_index > 88) {
        state->step_index = 88;
    }
    return (int16_t)state->predictor;
}

size_t echobean_ima_adpcm_decode(
    echobean_ima_adpcm_state_t *state,
    const uint8_t *adpcm,
    size_t adpcm_len,
    int16_t *out_pcm,
    size_t out_pcm_cap)
{
    if (!state || !adpcm || adpcm_len == 0) {
        return 0;
    }
    if (state->step_index < 0) {
        state->step_index = 0;
    } else if (state->step_index > 88) {
        state->step_index = 88;
    }
    size_t decoded = 0;
    for (size_t i = 0; i < adpcm_len; ++i) {
        uint8_t byte_val = adpcm[i];
        int16_t s0 = ima_adpcm_decode_nibble(state, (uint8_t)(byte_val & 0x0FU));
        if (out_pcm) {
            if (decoded >= out_pcm_cap) {
                break;
            }
            out_pcm[decoded] = s0;
        }
        decoded++;

        int16_t s1 = ima_adpcm_decode_nibble(state, (uint8_t)((byte_val >> 4) & 0x0FU));
        if (out_pcm) {
            if (decoded >= out_pcm_cap) {
                break;
            }
            out_pcm[decoded] = s1;
        }
        decoded++;
    }
    return decoded;
}

int echobean_cw2017_soc_from_regs(uint8_t soc_int, uint8_t soc_dec)
{
    int pct = ((int)soc_int * 256 + (int)soc_dec + 128) >> 8;
    if (pct < 0) {
        return 0;
    }
    if (pct > 100) {
        return 100;
    }
    return pct;
}

float echobean_cw2017_vcell_mv_from_regs(uint8_t msb, uint8_t lsb)
{
    uint16_t raw14 = (uint16_t)(((uint16_t)msb << 8) | (uint16_t)lsb) & 0x3FFFU;
    return (float)raw14 * 0.3125f; /* 312.5 uV per LSB */
}

folotoy_key_t echobean_adc_mv_to_key(int millivolts)
{
    if (millivolts < 0 || millivolts >= FOLOTOY_ADC_MV_RELEASE_MIN) {
        return FOLOTOY_KEY_NONE;
    }
    if (millivolts <= FOLOTOY_ADC_MV_UP_MAX) {
        return FOLOTOY_KEY_UP;
    }
    if (millivolts >= FOLOTOY_ADC_MV_DOWN_MIN && millivolts <= FOLOTOY_ADC_MV_DOWN_MAX) {
        return FOLOTOY_KEY_DOWN;
    }
    if (millivolts >= FOLOTOY_ADC_MV_OK_MIN && millivolts <= FOLOTOY_ADC_MV_OK_MAX) {
        return FOLOTOY_KEY_OK;
    }
    /* Zero dead-zone fallback for overridden custom macro boundaries */
    if (millivolts < FOLOTOY_ADC_MV_DOWN_MIN) {
        return FOLOTOY_KEY_UP;
    }
    if (millivolts < FOLOTOY_ADC_MV_OK_MIN) {
        return FOLOTOY_KEY_DOWN;
    }
    return FOLOTOY_KEY_OK;
}

uint8_t echobean_compute_audio_level_pct(const int16_t *pcm, size_t sample_count)
{
    if (!pcm || sample_count == 0) {
        return 0;
    }
    uint64_t sum_abs = 0;
    for (size_t i = 0; i < sample_count; ++i) {
        int32_t v = (int32_t)pcm[i];
        sum_abs += (uint64_t)(v < 0 ? -v : v);
    }
    uint32_t avg_abs = (uint32_t)(sum_abs / (uint64_t)sample_count);
    if (avg_abs <= 80U) {
        return 0;
    }
    uint32_t scaled = ((avg_abs - 80U) * 100U) / 4200U;
    return (uint8_t)(scaled > 100U ? 100U : scaled);
}

int echobean_format_status_text(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    char *buf,
    size_t buf_size)
{
    if (!buf || buf_size == 0) {
        return -1;
    }
    switch (state) {
    case ECHOBEAN_STATE_CONNECTING:
    case ECHOBEAN_STATE_SYNCING:
        return snprintf(buf, buf_size, "SYNCING");
    case ECHOBEAN_STATE_RECORDING:
        return snprintf(buf, buf_size, "REC");
    case ECHOBEAN_STATE_OFFLINE_RECORDING:
        return snprintf(buf, buf_size, "OFFLINE REC");
    case ECHOBEAN_STATE_BLE_RECORDING:
        return snprintf(buf, buf_size, "BLE REC");
    case ECHOBEAN_STATE_ERROR:
        return snprintf(buf, buf_size, "ERR");
    case ECHOBEAN_STATE_IDLE:
    default:
        if (committed_chunks == 0) {
            return snprintf(buf, buf_size, "READY");
        }
        return snprintf(buf, buf_size, "%lu SAVED", (unsigned long)committed_chunks);
    }
}

int echobean_build_endpoint_url(
    char *buf,
    size_t buf_size,
    const char *scheme,
    const char *host,
    uint16_t port,
    const char *path)
{
    if (!buf || buf_size == 0 || !scheme || !host || host[0] == '\0') {
        return -1;
    }
    const char *eff_path = path ? path : "";
    bool is_tls_scheme = (strcmp(scheme, "https") == 0 || strcmp(scheme, "wss") == 0);
    bool is_plain_scheme = (strcmp(scheme, "http") == 0 || strcmp(scheme, "ws") == 0);
    bool omit_port = (port == 0) ||
                     (is_tls_scheme && port == 443U) ||
                     (is_plain_scheme && port == 80U);
    int n = 0;
    if (omit_port) {
        n = snprintf(buf, buf_size, "%s://%s%s", scheme, host, eff_path);
    } else {
        n = snprintf(buf, buf_size, "%s://%s:%u%s", scheme, host, (unsigned)port, eff_path);
    }
    return (n > 0 && (size_t)n < buf_size) ? n : -1;
}

static const char *find_json_key_value(const char *json, const char *key)
{
    if (!json || !key) {
        return NULL;
    }
    size_t key_len = strlen(key);
    const char *p = json;
    while (*p != '\0') {
        if (*p == '"') {
            p++;
            if (strncmp(p, key, key_len) == 0 && p[key_len] == '"') {
                p += key_len + 1;
                while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
                    p++;
                }
                if (*p == ':') {
                    p++;
                    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
                        p++;
                    }
                    return p;
                }
            }
            /* Skip rest of string safely */
            while (*p != '\0' && *p != '"') {
                if (*p == '\\' && p[1] != '\0') {
                    p += 2;
                } else {
                    p++;
                }
            }
            if (*p == '"') {
                p++;
            }
        } else {
            p++;
        }
    }
    return NULL;
}

int echobean_parse_chunk_committed_json(
    const char *json,
    char *out_transcript,
    size_t out_cap,
    bool *out_is_highlight)
{
    if (out_transcript && out_cap > 0) {
        out_transcript[0] = '\0';
    }
    if (out_is_highlight) {
        *out_is_highlight = false;
    }
    if (!json || strstr(json, "\"chunk_committed\"") == NULL) {
        return -1;
    }

    const char *hl_val = find_json_key_value(json, "is_highlight");
    if (hl_val && out_is_highlight) {
        *out_is_highlight = (strncmp(hl_val, "true", 4) == 0);
    }

    const char *tr_val = find_json_key_value(json, "transcript");
    if (tr_val && *tr_val == '"' && out_transcript && out_cap > 0) {
        tr_val++;
        size_t w = 0;
        while (*tr_val != '\0' && *tr_val != '"' && w + 1 < out_cap) {
            if (*tr_val == '\\' && tr_val[1] != '\0') {
                char esc = tr_val[1];
                if (esc == 'n') {
                    out_transcript[w++] = ' ';
                } else if (esc == 'r') {
                    /* skip */
                } else if (esc == 't') {
                    out_transcript[w++] = ' ';
                } else if (esc == '"' || esc == '\\' || esc == '/') {
                    out_transcript[w++] = esc;
                } else {
                    out_transcript[w++] = esc;
                }
                tr_val += 2;
            } else {
                out_transcript[w++] = *tr_val++;
            }
        }
        out_transcript[w] = '\0';
    }
    return 0;
}

static size_t json_escape_into(char *dst, size_t dst_cap, const char *src)
{
    if (!dst || dst_cap == 0) {
        return 0;
    }
    if (!src) {
        dst[0] = '\0';
        return 0;
    }
    size_t w = 0;
    for (size_t i = 0; src[i] != '\0' && w + 1 < dst_cap; ++i) {
        unsigned char c = (unsigned char)src[i];
        const char *esc = NULL;
        if (c == '"') {
            esc = "\\\"";
        } else if (c == '\\') {
            esc = "\\\\";
        } else if (c == '\n') {
            esc = "\\n";
        } else if (c == '\r') {
            esc = "\\r";
        } else if (c == '\t') {
            esc = "\\t";
        }
        if (esc != NULL) {
            if (w + 2 >= dst_cap) {
                break;
            }
            dst[w++] = esc[0];
            dst[w++] = esc[1];
        } else if (c >= 0x20U) {
            dst[w++] = (char)c;
        }
    }
    dst[w] = '\0';
    return w;
}

int echobean_build_start_frame_json(
    char *buf,
    size_t buf_size,
    const echobean_streamer_config_t *cfg,
    const char *session_id,
    int battery_pct)
{
    if (!buf || buf_size == 0 || !cfg) {
        return -1;
    }
    char dev_id[96];
    char dev_name[128];
    char fw_ver[48];
    char sess[96];
    json_escape_into(dev_id, sizeof(dev_id), cfg->device_id ? cfg->device_id : "folotoy-passport-01");
    json_escape_into(dev_name, sizeof(dev_name), cfg->device_name ? cfg->device_name : "FoloToy AI Passport");
    json_escape_into(fw_ver, sizeof(fw_ver), cfg->firmware_version ? cfg->firmware_version : "1.0.0");
    json_escape_into(sess, sizeof(sess), session_id ? session_id : "passport_01");

    const char *codec = cfg->use_adpcm ? "adpcm" : "pcm16";
    uint16_t chunk_sec = cfg->chunk_sec ? cfg->chunk_sec : 15;
    char bat_field[24];
    if (battery_pct >= 0 && battery_pct <= 100) {
        snprintf(bat_field, sizeof(bat_field), "%d", battery_pct);
    } else {
        snprintf(bat_field, sizeof(bat_field), "null");
    }

    int written = snprintf(
        buf,
        buf_size,
        "{\"type\":\"start\",\"device_type\":\"esp32\",\"device_id\":\"%s\","
        "\"device_name\":\"%s\",\"firmware_version\":\"%s\",\"battery_pct\":%s,"
        "\"transport\":\"wifi\",\"session_id\":\"%s\",\"codec\":\"%s\","
        "\"sample_rate\":%d,\"channels\":%d,\"chunk_sec\":%u,\"sync\":true}",
        dev_id,
        dev_name,
        fw_ver,
        bat_field,
        sess,
        codec,
        ECHOBEAN_STREAMER_SAMPLE_RATE,
        ECHOBEAN_STREAMER_CHANNELS,
        (unsigned)chunk_sec);
    return (written > 0 && (size_t)written < buf_size) ? written : -1;
}

int echobean_build_highlight_frame_json(char *buf, size_t buf_size, const char *note)
{
    if (!buf || buf_size == 0) {
        return -1;
    }
    char esc_note[192];
    const char *eff = (note && note[0] != '\0') ? note : "passport_up_key";
    json_escape_into(esc_note, sizeof(esc_note), eff);
    int written = snprintf(buf, buf_size, "{\"type\":\"highlight\",\"note\":\"%s\"}", esc_note);
    return (written > 0 && (size_t)written < buf_size) ? written : -1;
}

int echobean_build_register_json(
    char *buf,
    size_t buf_size,
    const echobean_streamer_config_t *cfg,
    int battery_pct,
    const char *ip_addr)
{
    if (!buf || buf_size == 0 || !cfg) {
        return -1;
    }
    char dev_id[96];
    char dev_name[128];
    char fw_ver[48];
    char ip_esc[64];
    json_escape_into(dev_id, sizeof(dev_id), cfg->device_id ? cfg->device_id : "folotoy-passport-01");
    json_escape_into(dev_name, sizeof(dev_name), cfg->device_name ? cfg->device_name : "FoloToy AI Passport");
    json_escape_into(fw_ver, sizeof(fw_ver), cfg->firmware_version ? cfg->firmware_version : "1.0.0");
    json_escape_into(ip_esc, sizeof(ip_esc), ip_addr ? ip_addr : "");

    char bat_field[24];
    if (battery_pct >= 0 && battery_pct <= 100) {
        snprintf(bat_field, sizeof(bat_field), "%d", battery_pct);
    } else {
        snprintf(bat_field, sizeof(bat_field), "null");
    }

    int written = snprintf(
        buf,
        buf_size,
        "{\"device_id\":\"%s\",\"vendor\":\"esp32\",\"device_name\":\"%s\","
        "\"firmware_version\":\"%s\",\"battery_pct\":%s,\"transport\":\"wifi\","
        "\"ip_address\":\"%s\","
        "\"metadata\":{\"board\":\"folotoy-ai-passport\",\"codec\":\"es8311\",\"psram_kb\":%d}}",
        dev_id,
        dev_name,
        fw_ver,
        bat_field,
        ip_esc,
        FOLOTOY_PSRAM_KB);
    return (written > 0 && (size_t)written < buf_size) ? written : -1;
}

int echobean_build_heartbeat_json(
    char *buf,
    size_t buf_size,
    const echobean_streamer_config_t *cfg,
    int battery_pct,
    const char *ip_addr)
{
    if (!buf || buf_size == 0 || !cfg) {
        return -1;
    }
    char dev_name[128];
    char fw_ver[48];
    char ip_esc[64];
    json_escape_into(dev_name, sizeof(dev_name), cfg->device_name ? cfg->device_name : "FoloToy AI Passport");
    json_escape_into(fw_ver, sizeof(fw_ver), cfg->firmware_version ? cfg->firmware_version : "1.0.0");
    json_escape_into(ip_esc, sizeof(ip_esc), ip_addr ? ip_addr : "");

    char bat_field[24];
    if (battery_pct >= 0 && battery_pct <= 100) {
        snprintf(bat_field, sizeof(bat_field), "%d", battery_pct);
    } else {
        snprintf(bat_field, sizeof(bat_field), "null");
    }

    int written = snprintf(
        buf,
        buf_size,
        "{\"battery_pct\":%s,\"firmware_version\":\"%s\",\"device_name\":\"%s\","
        "\"vendor\":\"esp32\",\"transport\":\"wifi\",\"ip_address\":\"%s\"}",
        bat_field,
        fw_ver,
        dev_name,
        ip_esc);
    return (written > 0 && (size_t)written < buf_size) ? written : -1;
}

/* ============================================================================
 * ESP-IDF Implementation (0 PSRAM FreeRTOS Audio + WS Streamer + CW2017)
 * ============================================================================ */

#ifdef ESP_PLATFORM

static const char *TAG = "echobean_passport";

#define WS_CONNECTED_BIT BIT0
#define WS_CLOSED_BIT    BIT1

typedef enum {
    WS_PKT_BINARY = 1,
    WS_PKT_TEXT = 2,
} ws_pkt_kind_t;

typedef struct {
    uint8_t kind;
    uint16_t len;
    /* Binary payload <= 960 B (ADPCM 120ms); PCM16 mode sends <= 960 B sub-slices */
    uint8_t data[ECHOBEAN_STREAMER_ADPCM_FRAME_BYTES];
} echobean_ws_pkt_t;

typedef struct {
    bool initialized;
    bool recording;
    bool offline_recording;
    bool ble_recording;
    bool ble_highlight_active;
    bool use_tls;
    volatile bool stop_requested;
    volatile bool flush_requested;
    volatile bool ble_drain_abort;
    uint16_t ble_seq;
    uint32_t ble_bytes_sent;
    int64_t ble_start_ms;

    echobean_streamer_config_t cfg;
    char host_buf[96];
    char device_id_buf[48];
    char device_name_buf[64];
    char fw_ver_buf[24];
    char token_buf[64];
    char session_id[48];

    echobean_stream_state_t state;
    uint32_t committed_chunks;
    int last_battery_pct;

    /* 120ms PCM scratch (3,840 B) + 960 B ADPCM scratch: zero large ring buffers */
    int16_t pcm_frame[ECHOBEAN_STREAMER_FRAME_SAMPLES];
    size_t pcm_fill;
    uint8_t adpcm_frame[ECHOBEAN_STREAMER_ADPCM_FRAME_BYTES];
    echobean_ima_adpcm_state_t adpcm_state;
    uint32_t chunk_bytes_sent;

    SemaphoreHandle_t lock;
    QueueHandle_t tx_queue;
    EventGroupHandle_t ws_events;
    TaskHandle_t audio_task;
    TaskHandle_t ws_tx_task;
    esp_websocket_client_handle_t ws_client;

    /* Optional standalone hardware handles */
    bool owns_i2c_bus;
    i2c_master_bus_handle_t i2c_bus;
    i2s_chan_handle_t i2s_rx_chan;
    esp_codec_dev_handle_t codec_dev;

    char ws_rx_buf[768];
    size_t ws_rx_len;
    bool ws_rx_text_active;
} echobean_ctx_t;

static echobean_ctx_t s_ctx;
/* Independent of s_ctx so early-boot CW2017 reads survive echobean_streamer_init() */
static i2c_master_bus_handle_t s_cw2017_bus;
static i2c_master_dev_handle_t s_cw2017_dev;

static void notify_status(echobean_stream_state_t new_state, const char *override_text)
{
    s_ctx.state = new_state;
    if (!s_ctx.cfg.status_cb) {
        return;
    }
    char text[48];
    if (override_text && override_text[0] != '\0') {
        snprintf(text, sizeof(text), "%s", override_text);
    } else {
        echobean_format_status_text(new_state, s_ctx.committed_chunks, text, sizeof(text));
    }
    s_ctx.cfg.status_cb(
        new_state,
        s_ctx.committed_chunks,
        s_ctx.last_battery_pct,
        text,
        s_ctx.cfg.status_user_ctx);
}

static void get_sta_ip_str(char *buf, size_t size)
{
    buf[0] = '\0';
    esp_netif_t *netif = esp_netif_get_handle_from_ifkey("WIFI_STA_DEF");
    if (!netif) {
        return;
    }
    esp_netif_ip_info_t info;
    if (esp_netif_get_ip_info(netif, &info) == ESP_OK) {
        snprintf(buf, size, IPSTR, IP2STR(&info.ip));
    }
}

static void generate_session_id(char *buf, size_t size)
{
    uint8_t mac[6] = {0};
    esp_read_mac(mac, ESP_MAC_WIFI_STA);
    uint64_t us = (uint64_t)esp_timer_get_time();
    snprintf(
        buf,
        size,
        "ft_%02x%02x%02x_%08lx",
        mac[3],
        mac[4],
        mac[5],
        (unsigned long)(us / 1000ULL));
}

static esp_err_t ensure_cw2017_dev(i2c_master_bus_handle_t bus_handle)
{
    if (!bus_handle) {
        return ESP_ERR_INVALID_STATE;
    }
    if (s_cw2017_dev != NULL && s_cw2017_bus == bus_handle) {
        return ESP_OK;
    }
    if (s_cw2017_dev != NULL) {
        i2c_master_bus_rm_device(s_cw2017_dev);
        s_cw2017_dev = NULL;
        s_cw2017_bus = NULL;
    }
    i2c_device_config_t dev_cfg = {
        .dev_addr_length = I2C_ADDR_BIT_LEN_7,
        .device_address = FOLOTOY_CW2017_I2C_ADDR,
        .scl_speed_hz = FOLOTOY_I2C_FREQ_HZ,
    };
    esp_err_t err = i2c_master_bus_add_device(bus_handle, &dev_cfg, &s_cw2017_dev);
    if (err == ESP_OK) {
        s_cw2017_bus = bus_handle;
    }
    return err;
}

int echobean_cw2017_read_soc(void *i2c_bus_handle, int *out_soc_pct, float *out_vcell_mv)
{
    i2c_master_bus_handle_t bus = (i2c_master_bus_handle_t)i2c_bus_handle;
    if (!bus) {
        bus = s_ctx.i2c_bus ? s_ctx.i2c_bus : s_cw2017_bus;
    }
    if (!bus || ensure_cw2017_dev(bus) != ESP_OK) {
        return -1;
    }

    /* Check MODE register (0x08); wake from sleep (0x30) to normal mode (0x00) if needed */
    uint8_t mode_reg = FOLOTOY_CW2017_REG_MODE;
    uint8_t mode_val = 0;
    if (i2c_master_transmit_receive(s_cw2017_dev, &mode_reg, 1, &mode_val, 1, 100) == ESP_OK) {
        if ((mode_val & 0x30U) != 0) {
            uint8_t wake_cmd[2] = {FOLOTOY_CW2017_REG_MODE, 0x00};
            i2c_master_transmit(s_cw2017_dev, wake_cmd, sizeof(wake_cmd), 100);
            vTaskDelay(pdMS_TO_TICKS(45));
        }
    }

    uint8_t soc_reg = FOLOTOY_CW2017_REG_SOC_INT;
    uint8_t soc_buf[2] = {0};
    if (i2c_master_transmit_receive(s_cw2017_dev, &soc_reg, 1, soc_buf, 2, 100) != ESP_OK) {
        return -1;
    }
    int pct = echobean_cw2017_soc_from_regs(soc_buf[0], soc_buf[1]);
    s_ctx.last_battery_pct = pct;
    if (out_soc_pct) {
        *out_soc_pct = pct;
    }

    if (out_vcell_mv) {
        uint8_t v_reg = FOLOTOY_CW2017_REG_VCELL_H;
        uint8_t v_buf[2] = {0};
        if (i2c_master_transmit_receive(s_cw2017_dev, &v_reg, 1, v_buf, 2, 100) == ESP_OK) {
            *out_vcell_mv = echobean_cw2017_vcell_mv_from_regs(v_buf[0], v_buf[1]);
        }
    }
    return 0;
}

static esp_err_t init_standalone_audio_hw(void)
{
    if (!s_ctx.i2c_bus) {
        i2c_master_bus_config_t i2c_cfg = {
            .clk_source = I2C_CLK_SRC_DEFAULT,
            .i2c_port = FOLOTOY_I2C_PORT,
            .scl_io_num = FOLOTOY_I2C_SCL_GPIO,
            .sda_io_num = FOLOTOY_I2C_SDA_GPIO,
            .glitch_ignore_cnt = 7,
            .flags.enable_internal_pullup = true,
        };
        ESP_ERROR_CHECK(i2c_new_master_bus(&i2c_cfg, &s_ctx.i2c_bus));
        s_ctx.owns_i2c_bus = true;
    }

    i2s_chan_config_t chan_cfg = I2S_CHANNEL_DEFAULT_CONFIG(FOLOTOY_I2S_PORT, I2S_ROLE_MASTER);
    chan_cfg.dma_desc_num = 6;
    chan_cfg.dma_frame_num = 480; /* 30ms DMA descriptor */
    ESP_ERROR_CHECK(i2s_new_channel(&chan_cfg, NULL, &s_ctx.i2s_rx_chan));

    i2s_std_config_t std_cfg = {
        .clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(ECHOBEAN_STREAMER_SAMPLE_RATE),
        .slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_MONO),
        .gpio_cfg = {
            .mclk = FOLOTOY_I2S_MCLK_GPIO,
            .bclk = FOLOTOY_I2S_BCLK_GPIO,
            .ws = FOLOTOY_I2S_WS_GPIO,
            .dout = FOLOTOY_I2S_DOUT_GPIO,
            .din = FOLOTOY_I2S_DIN_GPIO,
            .invert_flags = {0},
        },
    };
    std_cfg.clk_cfg.mclk_multiple = I2S_MCLK_MULTIPLE_256;
    ESP_ERROR_CHECK(i2s_channel_init_std_mode(s_ctx.i2s_rx_chan, &std_cfg));
    ESP_ERROR_CHECK(i2s_channel_enable(s_ctx.i2s_rx_chan));

    audio_codec_i2s_cfg_t i2s_data_cfg = {
        .port = FOLOTOY_I2S_PORT,
        .rx_handle = s_ctx.i2s_rx_chan,
        .tx_handle = NULL,
    };
    const audio_codec_data_if_t *data_if = audio_codec_new_i2s_data(&i2s_data_cfg);

    /* esp_codec_dev expects an 8-bit shifted I2C address (e.g. ES8311_CODEC_DEFAULT_ADDR = 0x30) */
    uint8_t es8311_7bit_addr = FOLOTOY_ES8311_I2C_ADDR;
    if (i2c_master_probe(s_ctx.i2c_bus, FOLOTOY_ES8311_I2C_ADDR, 50) != ESP_OK) {
        if (i2c_master_probe(s_ctx.i2c_bus, (uint16_t)(FOLOTOY_ES8311_I2C_ADDR + 1U), 50) == ESP_OK) {
            es8311_7bit_addr = (uint8_t)(FOLOTOY_ES8311_I2C_ADDR + 1U);
        } else {
            ESP_LOGW(TAG, "ES8311 I2C probe missed 0x%02X/0x%02X, falling back to default 0x%02X",
                     FOLOTOY_ES8311_I2C_ADDR, FOLOTOY_ES8311_I2C_ADDR + 1U, ES8311_CODEC_DEFAULT_ADDR);
        }
    }
    uint8_t es8311_ctrl_addr = (uint8_t)(es8311_7bit_addr << 1);

    audio_codec_i2c_cfg_t ctrl_i2c_cfg = {
        .port = FOLOTOY_I2C_PORT,
        .addr = es8311_ctrl_addr,
        .bus_handle = s_ctx.i2c_bus,
    };
    const audio_codec_ctrl_if_t *ctrl_if = audio_codec_new_i2c_ctrl(&ctrl_i2c_cfg);
    if (!ctrl_if) {
        ESP_LOGE(TAG, "Failed to create ES8311 I2C ctrl interface (7-bit=0x%02X ctrl=0x%02X)",
                 es8311_7bit_addr, es8311_ctrl_addr);
        return ESP_FAIL;
    }

    es8311_codec_cfg_t es8311_cfg = {
        .codec_mode = ESP_CODEC_DEV_WORK_MODE_ADC,
        .ctrl_if = ctrl_if,
        .gpio_if = audio_codec_new_gpio(),
        .pa_pin = -1,
        .use_mclk = true,
    };
    const audio_codec_if_t *codec_if = es8311_codec_new(&es8311_cfg);
    if (!codec_if) {
        ESP_LOGE(TAG, "Failed to create ES8311 codec interface (ctrl=0x%02X)", es8311_ctrl_addr);
        return ESP_FAIL;
    }
    esp_codec_dev_cfg_t dev_cfg = {
        .codec_if = codec_if,
        .data_if = data_if,
        .dev_type = ESP_CODEC_DEV_TYPE_IN,
    };
    s_ctx.codec_dev = esp_codec_dev_new(&dev_cfg);
    if (!s_ctx.codec_dev) {
        return ESP_FAIL;
    }

    esp_codec_dev_sample_info_t fs = {
        .bits_per_sample = 16,
        .channel = 1,
        .sample_rate = ECHOBEAN_STREAMER_SAMPLE_RATE,
    };
    esp_err_t open_err = esp_codec_dev_open(s_ctx.codec_dev, &fs);
    if (open_err != ESP_OK) {
        ESP_LOGE(TAG, "ES8311 open failed (%s, 7-bit=0x%02X ctrl=0x%02X)",
                 esp_err_to_name(open_err), es8311_7bit_addr, es8311_ctrl_addr);
        esp_codec_dev_delete(s_ctx.codec_dev);
        s_ctx.codec_dev = NULL;
        return open_err;
    }
    esp_codec_dev_set_in_gain(s_ctx.codec_dev, 24.0f);
    ESP_LOGI(TAG, "ES8311 codec initialized (I2C0 7-bit=0x%02X ctrl=0x%02X, I2S0 16kHz mono)",
             es8311_7bit_addr, es8311_ctrl_addr);
    return ESP_OK;
}

static bool enqueue_packet(ws_pkt_kind_t kind, const void *payload, size_t len, TickType_t wait_ticks)
{
    if (!s_ctx.tx_queue || len > sizeof(((echobean_ws_pkt_t *)0)->data)) {
        return false;
    }
    echobean_ws_pkt_t pkt = {
        .kind = (uint8_t)kind,
        .len = (uint16_t)len,
    };
    if (len > 0 && payload != NULL) {
        memcpy(pkt.data, payload, len);
    }
    return xQueueSend(s_ctx.tx_queue, &pkt, wait_ticks) == pdTRUE;
}

static uint32_t get_chunk_byte_limit(void)
{
    uint32_t chunk_sec = s_ctx.cfg.chunk_sec ? s_ctx.cfg.chunk_sec : 15U;
    if (s_ctx.cfg.use_adpcm) {
        return chunk_sec * (uint32_t)ECHOBEAN_STREAMER_SAMPLE_RATE * (uint32_t)ECHOBEAN_STREAMER_CHANNELS / 2U;
    }
    return chunk_sec * (uint32_t)ECHOBEAN_STREAMER_SAMPLE_RATE * (uint32_t)ECHOBEAN_STREAMER_CHANNELS * 2U;
}

/* Flush accumulated PCM samples (up to 120ms) into <=960B WS packet(s) and align ADPCM state on chunk boundaries. */
static void encode_and_queue_pcm_frame(bool is_boundary_flush)
{
    size_t samples = s_ctx.pcm_fill;
    if (samples == 0) {
        return;
    }
    if (s_ctx.cfg.level_cb) {
        uint8_t level = echobean_compute_audio_level_pct(s_ctx.pcm_frame, samples);
        s_ctx.cfg.level_cb(level, s_ctx.cfg.level_user_ctx);
    }
    s_ctx.pcm_fill = 0;

    if (!s_ctx.offline_recording && !s_ctx.cfg.use_adpcm) {
        const uint8_t *raw = (const uint8_t *)s_ctx.pcm_frame;
        size_t total_bytes = samples * sizeof(int16_t);
        size_t offset = 0;
        while (offset < total_bytes) {
            size_t piece = total_bytes - offset;
            if (piece > ECHOBEAN_STREAMER_ADPCM_FRAME_BYTES) {
                piece = ECHOBEAN_STREAMER_ADPCM_FRAME_BYTES;
            }
            enqueue_packet(WS_PKT_BINARY, raw + offset, piece, pdMS_TO_TICKS(50));
            s_ctx.chunk_bytes_sent += (uint32_t)piece;
            offset += piece;
        }
        if (is_boundary_flush || s_ctx.chunk_bytes_sent >= get_chunk_byte_limit()) {
            s_ctx.chunk_bytes_sent = 0;
        }
        return;
    }

    if (is_boundary_flush && (samples & 1U)) {
        if (samples < ECHOBEAN_STREAMER_FRAME_SAMPLES) {
            s_ctx.pcm_frame[samples++] = 0;
        } else {
            samples -= 1U;
        }
    }

    if (s_ctx.offline_recording) {
        size_t est_bytes = (samples + (s_ctx.adpcm_state.has_pending_nibble ? 1U : 0U)) / 2U;
        size_t cap = echobean_offline_slot_capacity_bytes();
        if (cap > 0 && echobean_offline_active_bytes() + est_bytes > cap) {
            /* Seamlessly roll over to a new flash slot with clean ADPCM state */
            (void)echobean_offline_commit_slot();
            echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
            if (echobean_offline_begin_slot(false) != ECHOBEAN_OFFLINE_OK) {
                ESP_LOGW(TAG, "Failed to roll over offline flash slot");
                return;
            }
        }
        size_t encoded = echobean_ima_adpcm_encode(
            &s_ctx.adpcm_state,
            s_ctx.pcm_frame,
            samples,
            s_ctx.adpcm_frame,
            sizeof(s_ctx.adpcm_frame));
        if (encoded > 0) {
            int wrc = echobean_offline_append_adpcm(s_ctx.adpcm_frame, encoded);
            if (wrc < 0) {
                ESP_LOGW(TAG, "Offline flash append failed: %d", wrc);
            }
        }
        if (is_boundary_flush) {
            echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
        }
        return;
    }

    uint32_t limit = get_chunk_byte_limit();
    size_t offset = 0;
    while (offset < samples) {
        size_t rem_samples = samples - offset;
        size_t max_bytes_before_limit = (s_ctx.chunk_bytes_sent < limit)
            ? (size_t)(limit - s_ctx.chunk_bytes_sent)
            : 0U;
        size_t take_samples = rem_samples;
        bool hit_limit = false;

        if (max_bytes_before_limit > 0 && (rem_samples / 2U) >= max_bytes_before_limit) {
            size_t boundary_samples = max_bytes_before_limit * 2U;
            if (boundary_samples > 0 && boundary_samples <= rem_samples) {
                take_samples = boundary_samples;
                hit_limit = true;
            }
        }

        size_t encoded = echobean_ima_adpcm_encode(
            &s_ctx.adpcm_state,
            s_ctx.pcm_frame + offset,
            take_samples,
            s_ctx.adpcm_frame,
            sizeof(s_ctx.adpcm_frame));
        if (encoded > 0) {
            if (!enqueue_packet(WS_PKT_BINARY, s_ctx.adpcm_frame, encoded, pdMS_TO_TICKS(50))) {
                ESP_LOGW(TAG, "TX queue full; dropped %u ADPCM bytes", (unsigned)encoded);
            }
            s_ctx.chunk_bytes_sent += (uint32_t)encoded;
        }

        offset += take_samples;
        if (hit_limit || s_ctx.chunk_bytes_sent >= limit) {
            echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
            s_ctx.chunk_bytes_sent = 0;
        }
    }

    if (is_boundary_flush) {
        echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
        s_ctx.chunk_bytes_sent = 0;
    }
}

static void handle_ws_text_message(const char *msg)
{
    if (!msg) {
        return;
    }
    char transcript[512];
    bool is_highlight = false;
    if (echobean_parse_chunk_committed_json(msg, transcript, sizeof(transcript), &is_highlight) == 0) {
        s_ctx.committed_chunks += 1;
        char status_buf[48];
        echobean_format_status_text(
            s_ctx.recording ? ECHOBEAN_STATE_RECORDING : ECHOBEAN_STATE_IDLE,
            s_ctx.committed_chunks,
            status_buf,
            sizeof(status_buf));
        ESP_LOGI(TAG, "Server committed chunk #%lu (hl=%d)", (unsigned long)s_ctx.committed_chunks, is_highlight ? 1 : 0);
        if (s_ctx.cfg.transcript_cb) {
            s_ctx.cfg.transcript_cb(
                s_ctx.committed_chunks,
                is_highlight,
                transcript,
                s_ctx.cfg.transcript_user_ctx);
        }
        notify_status(
            s_ctx.recording ? ECHOBEAN_STATE_RECORDING : ECHOBEAN_STATE_IDLE,
            status_buf);
    } else if (strstr(msg, "\"highlight_recorded\"") != NULL) {
        ESP_LOGI(TAG, "Server recorded highlight marker");
    }
}

static void ws_event_handler(void *arg, esp_event_base_t base, int32_t event_id, void *event_data)
{
    (void)arg;
    (void)base;
    esp_websocket_event_data_t *data = (esp_websocket_event_data_t *)event_data;
    switch (event_id) {
    case WEBSOCKET_EVENT_CONNECTED:
        s_ctx.ws_rx_len = 0;
        s_ctx.ws_rx_text_active = false;
        xEventGroupSetBits(s_ctx.ws_events, WS_CONNECTED_BIT);
        xEventGroupClearBits(s_ctx.ws_events, WS_CLOSED_BIT);
        ESP_LOGI(TAG, "WebSocket connected");
        break;
    case WEBSOCKET_EVENT_DISCONNECTED:
    case WEBSOCKET_EVENT_CLOSED:
        s_ctx.ws_rx_len = 0;
        s_ctx.ws_rx_text_active = false;
        xEventGroupClearBits(s_ctx.ws_events, WS_CONNECTED_BIT);
        xEventGroupSetBits(s_ctx.ws_events, WS_CLOSED_BIT);
        break;
    case WEBSOCKET_EVENT_DATA:
        if (data && data->data_ptr && data->data_len > 0) {
            if (data->op_code == 0x01) {
                if (data->payload_offset == 0) {
                    s_ctx.ws_rx_len = 0;
                    s_ctx.ws_rx_text_active = true;
                }
            } else if (data->op_code != 0x00) {
                s_ctx.ws_rx_len = 0;
                s_ctx.ws_rx_text_active = false;
                break;
            }
            if (!s_ctx.ws_rx_text_active) {
                break;
            }
            size_t avail = (sizeof(s_ctx.ws_rx_buf) - 1U > s_ctx.ws_rx_len)
                ? (sizeof(s_ctx.ws_rx_buf) - 1U - s_ctx.ws_rx_len)
                : 0U;
            size_t copy_len = (size_t)data->data_len;
            if (copy_len > avail) {
                copy_len = avail;
            }
            if (copy_len > 0) {
                memcpy(s_ctx.ws_rx_buf + s_ctx.ws_rx_len, data->data_ptr, copy_len);
                s_ctx.ws_rx_len += copy_len;
            }
            size_t end_off = (size_t)data->payload_offset + (size_t)data->data_len;
            bool payload_done = (data->payload_len <= 0) || (end_off >= (size_t)data->payload_len);
            if (payload_done && data->fin) {
                s_ctx.ws_rx_buf[s_ctx.ws_rx_len] = '\0';
                s_ctx.ws_rx_len = 0;
                s_ctx.ws_rx_text_active = false;
                handle_ws_text_message(s_ctx.ws_rx_buf);
            }
        }
        break;
    default:
        break;
    }
}

static void ws_tx_task_fn(void *arg)
{
    (void)arg;
    echobean_ws_pkt_t pkt;
    while (true) {
        if (xQueueReceive(s_ctx.tx_queue, &pkt, pdMS_TO_TICKS(100)) == pdTRUE) {
            if (s_ctx.ws_client && esp_websocket_client_is_connected(s_ctx.ws_client)) {
                if (pkt.kind == WS_PKT_BINARY) {
                    esp_websocket_client_send_bin(
                        s_ctx.ws_client,
                        (const char *)pkt.data,
                        pkt.len,
                        pdMS_TO_TICKS(1500));
                } else if (pkt.kind == WS_PKT_TEXT) {
                    esp_websocket_client_send_text(
                        s_ctx.ws_client,
                        (const char *)pkt.data,
                        pkt.len,
                        pdMS_TO_TICKS(1500));
                }
            }
            continue;
        }
        if (s_ctx.stop_requested && uxQueueMessagesWaiting(s_ctx.tx_queue) == 0) {
            break;
        }
    }
    s_ctx.ws_tx_task = NULL;
    vTaskDelete(NULL);
}

static bool send_ble_control_json(uint8_t pkt_type, const char *json)
{
    uint8_t pkt[ECHOBEAN_BLE_MAX_PKT_BYTES];
    uint8_t flags = ECHOBEAN_BLE_FLAG_ADPCM_16K |
                    (s_ctx.ble_highlight_active ? ECHOBEAN_BLE_FLAG_HIGHLIGHT : 0U);
    size_t payload_len = json ? strlen(json) : 0U;
    size_t pkt_len = echobean_ble_pack_control_pkt(
        pkt_type,
        s_ctx.ble_seq++,
        flags,
        (const uint8_t *)json,
        payload_len,
        pkt,
        sizeof(pkt));
    if (pkt_len == 0) {
        return false;
    }
    return echobean_ble_audio_send_packet(pkt, pkt_len, 4) == 0;
}

static bool send_ble_pcm_samples(const int16_t *pcm, size_t sample_count)
{
    if (!pcm || sample_count < 2U) {
        return true;
    }
    /* Ensure even sample count for self-decoding ADPCM packet */
    sample_count &= ~1U;
    size_t max_notify = echobean_ble_audio_max_notify_len();
    size_t max_adpcm = (max_notify > (ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES))
        ? (max_notify - (ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES))
        : 12U;
    if (max_adpcm > ECHOBEAN_BLE_AUDIO_ADPCM_BYTES) {
        max_adpcm = ECHOBEAN_BLE_AUDIO_ADPCM_BYTES;
    }
    size_t max_samples_per_pkt = max_adpcm * 2U;

    uint8_t pkt[ECHOBEAN_BLE_MAX_PKT_BYTES];
    size_t offset = 0;
    while (offset < sample_count) {
        size_t take = sample_count - offset;
        if (take > max_samples_per_pkt) {
            take = max_samples_per_pkt;
        }
        take &= ~1U;
        if (take == 0) {
            break;
        }
        size_t pkt_len = echobean_ble_pack_audio_frame(
            &s_ctx.adpcm_state,
            s_ctx.ble_seq++,
            s_ctx.ble_highlight_active,
            pcm + offset,
            take,
            pkt,
            sizeof(pkt));
        if (pkt_len == 0) {
            return false;
        }
        if (echobean_ble_audio_send_packet(pkt, pkt_len, 2) == 0) {
            s_ctx.ble_bytes_sent += (uint32_t)(take / 2U);
        } else if (!echobean_ble_audio_is_subscribed()) {
            return false;
        }
        offset += take;
    }
    return true;
}

static void audio_capture_task_fn(void *arg)
{
    (void)arg;
    const size_t sub_samples = 480; /* 30ms I2S read so button flush responds in <=30ms */
    int16_t sub_buf[480];
    uint8_t ble_level_div = 0;

    while (!s_ctx.stop_requested) {
        size_t read_samples = s_ctx.ble_recording ? ECHOBEAN_BLE_AUDIO_FRAME_SAMPLES : sub_samples;
        size_t read_bytes = read_samples * sizeof(int16_t);

        if (s_ctx.codec_dev) {
            if (esp_codec_dev_read(s_ctx.codec_dev, sub_buf, (int)read_bytes) != ESP_OK) {
                vTaskDelay(pdMS_TO_TICKS(10));
                continue;
            }
        } else {
            size_t bytes_read = 0;
            if (!s_ctx.i2s_rx_chan ||
                i2s_channel_read(s_ctx.i2s_rx_chan, sub_buf, read_bytes, &bytes_read, pdMS_TO_TICKS(100)) != ESP_OK ||
                bytes_read == 0) {
                vTaskDelay(pdMS_TO_TICKS(5));
                continue;
            }
            read_samples = bytes_read / sizeof(int16_t);
        }

        xSemaphoreTake(s_ctx.lock, portMAX_DELAY);
        if (s_ctx.ble_recording) {
            /* Update UI level meter at ~12.5 Hz (every 4 x 20ms frames) to keep LVGL smooth */
            if (s_ctx.cfg.level_cb && ((ble_level_div++ & 0x03U) == 0U)) {
                uint8_t level = echobean_compute_audio_level_pct(sub_buf, read_samples);
                s_ctx.cfg.level_cb(level, s_ctx.cfg.level_user_ctx);
            }

            if (echobean_ble_audio_is_subscribed()) {
                (void)send_ble_pcm_samples(sub_buf, read_samples);

                if (s_ctx.flush_requested) {
                    s_ctx.flush_requested = false;
                    int64_t now_ms = esp_timer_get_time() / 1000LL;
                    uint32_t dur_ms = (now_ms > s_ctx.ble_start_ms)
                        ? (uint32_t)(now_ms - s_ctx.ble_start_ms)
                        : 0U;
                    char end_json[96];
                    if (echobean_ble_build_session_end_json(
                            end_json,
                            sizeof(end_json),
                            s_ctx.ble_highlight_active,
                            s_ctx.ble_bytes_sent,
                            dur_ms) > 0) {
                        (void)send_ble_control_json(ECHOBEAN_BLE_PKT_SESSION_END, end_json);
                    }
                    s_ctx.committed_chunks += 1;
                    s_ctx.ble_highlight_active = false;
                    s_ctx.ble_bytes_sent = 0;
                    s_ctx.ble_start_ms = now_ms;
                    echobean_ima_adpcm_reset(&s_ctx.adpcm_state);

                    char start_json[96];
                    if (echobean_ble_build_session_start_json(
                            start_json,
                            sizeof(start_json),
                            s_ctx.fw_ver_buf) > 0) {
                        (void)send_ble_control_json(ECHOBEAN_BLE_PKT_SESSION_START, start_json);
                    }
                    notify_status(ECHOBEAN_STATE_BLE_RECORDING, NULL);
                }
            } else {
                /* Seamless mid-recording failover to 5MB Flash Offline Cache if iPhone disconnects */
                ESP_LOGW(TAG, "iPhone BLE link dropped mid-recording -> failing over to 5MB Flash");
                s_ctx.ble_recording = false;
                echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
                if (echobean_offline_begin_slot(s_ctx.ble_highlight_active) == ECHOBEAN_OFFLINE_OK) {
                    s_ctx.offline_recording = true;
                    s_ctx.pcm_fill = 0;
                    memcpy(s_ctx.pcm_frame, sub_buf, read_samples * sizeof(int16_t));
                    s_ctx.pcm_fill = read_samples;
                    notify_status(ECHOBEAN_STATE_OFFLINE_RECORDING, NULL);
                } else {
                    s_ctx.stop_requested = true;
                }
            }
            xSemaphoreGive(s_ctx.lock);
            continue;
        }

        size_t sample_offset = 0;
        while (sample_offset < read_samples) {
            size_t space = ECHOBEAN_STREAMER_FRAME_SAMPLES - s_ctx.pcm_fill;
            size_t copy_samples = read_samples - sample_offset;
            if (copy_samples > space) {
                copy_samples = space;
            }
            memcpy(
                s_ctx.pcm_frame + s_ctx.pcm_fill,
                sub_buf + sample_offset,
                copy_samples * sizeof(int16_t));
            s_ctx.pcm_fill += copy_samples;
            sample_offset += copy_samples;
            if (s_ctx.pcm_fill >= ECHOBEAN_STREAMER_FRAME_SAMPLES) {
                encode_and_queue_pcm_frame(false);
            }
        }

        bool do_flush = s_ctx.flush_requested;
        if (do_flush) {
            s_ctx.flush_requested = false;
        }
        if (do_flush && s_ctx.pcm_fill > 0) {
            encode_and_queue_pcm_frame(true);
        }
        if (do_flush) {
            echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
            s_ctx.chunk_bytes_sent = 0;
            if (s_ctx.offline_recording) {
                if (echobean_offline_active_bytes() > 0) {
                    (void)echobean_offline_commit_slot();
                    (void)echobean_offline_begin_slot(false);
                }
                notify_status(ECHOBEAN_STATE_OFFLINE_RECORDING, NULL);
            } else {
                static const char k_flush_cmd[] = "{\"type\":\"flush\"}";
                enqueue_packet(WS_PKT_TEXT, k_flush_cmd, sizeof(k_flush_cmd) - 1U, pdMS_TO_TICKS(50));
                notify_status(ECHOBEAN_STATE_SYNCING, NULL);
            }
        }
        xSemaphoreGive(s_ctx.lock);
    }

    /* Final drain before stop */
    xSemaphoreTake(s_ctx.lock, portMAX_DELAY);
    if (!s_ctx.ble_recording && s_ctx.pcm_fill > 0) {
        encode_and_queue_pcm_frame(true);
    }
    xSemaphoreGive(s_ctx.lock);

    s_ctx.audio_task = NULL;
    vTaskDelete(NULL);
}

static bool endpoint_is_resolved(void)
{
    return s_ctx.host_buf[0] != '\0' && strcmp(s_ctx.host_buf, "auto") != 0;
}

static int post_json_endpoint(const char *path, const char *json_body)
{
    if (!endpoint_is_resolved()) {
        return -1;
    }
    char url[256];
    const char *scheme = s_ctx.use_tls ? "https" : "http";
    if (echobean_build_endpoint_url(url, sizeof(url), scheme, s_ctx.host_buf, s_ctx.cfg.port, path) < 0) {
        return -1;
    }

    esp_http_client_config_t http_cfg = {
        .url = url,
        .method = HTTP_METHOD_POST,
        .timeout_ms = 6000,
#ifdef CONFIG_MBEDTLS_CERTIFICATE_BUNDLE
        .crt_bundle_attach = s_ctx.use_tls ? esp_crt_bundle_attach : NULL,
#endif
    };
    esp_http_client_handle_t client = esp_http_client_init(&http_cfg);
    if (!client) {
        return -1;
    }
    esp_http_client_set_header(client, "Content-Type", "application/json");
    if (s_ctx.token_buf[0] != '\0') {
        esp_http_client_set_header(client, "X-Device-Token", s_ctx.token_buf);
    }
    esp_http_client_set_post_field(client, json_body, (int)strlen(json_body));

    esp_err_t err = esp_http_client_perform(client);
    int status = esp_http_client_get_status_code(client);
    esp_http_client_cleanup(client);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "HTTP POST %s failed: %s", path, esp_err_to_name(err));
        return -1;
    }
    if (status < 200 || status >= 300) {
        ESP_LOGW(TAG, "HTTP POST %s returned HTTP %d", path, status);
        return -status;
    }
    return 0;
}

static bool http_write_all(esp_http_client_handle_t client, const uint8_t *data, size_t len)
{
    size_t sent = 0;
    while (sent < len) {
        int w = esp_http_client_write(client, (const char *)(data + sent), (int)(len - sent));
        if (w <= 0) {
            return false;
        }
        sent += (size_t)w;
    }
    return true;
}

int echobean_streamer_init(const echobean_streamer_config_t *cfg)
{
    if (!cfg) {
        return -1;
    }
    if (s_ctx.initialized) {
        return 0;
    }

    memset(&s_ctx, 0, sizeof(s_ctx));
    s_ctx.last_battery_pct = -1;
    snprintf(s_ctx.host_buf, sizeof(s_ctx.host_buf), "%s",
             (cfg->host && cfg->host[0] != '\0') ? cfg->host : "auto");
    snprintf(s_ctx.device_id_buf, sizeof(s_ctx.device_id_buf), "%s",
             (cfg->device_id && cfg->device_id[0]) ? cfg->device_id : "folotoy-passport-01");
    snprintf(s_ctx.device_name_buf, sizeof(s_ctx.device_name_buf), "%s",
             (cfg->device_name && cfg->device_name[0]) ? cfg->device_name : "FoloToy AI Passport");
    snprintf(s_ctx.fw_ver_buf, sizeof(s_ctx.fw_ver_buf), "%s",
             (cfg->firmware_version && cfg->firmware_version[0]) ? cfg->firmware_version : "1.0.0");
    if (cfg->auth_token) {
        snprintf(s_ctx.token_buf, sizeof(s_ctx.token_buf), "%s", cfg->auth_token);
    }

    s_ctx.cfg = *cfg;
    s_ctx.use_tls = cfg->use_tls;
    s_ctx.cfg.host = s_ctx.host_buf;
    s_ctx.cfg.device_id = s_ctx.device_id_buf;
    s_ctx.cfg.device_name = s_ctx.device_name_buf;
    s_ctx.cfg.firmware_version = s_ctx.fw_ver_buf;
    s_ctx.cfg.auth_token = s_ctx.token_buf;
    if (s_ctx.cfg.port == 0) {
        s_ctx.cfg.port = 8765;
    }
    if (s_ctx.cfg.chunk_sec == 0) {
        s_ctx.cfg.chunk_sec = 15;
    }

    s_ctx.lock = xSemaphoreCreateMutex();
    if (!cfg->ble_only_mode) {
        s_ctx.tx_queue = xQueueCreate(ECHOBEAN_STREAMER_QUEUE_SLOTS, sizeof(echobean_ws_pkt_t));
        s_ctx.ws_events = xEventGroupCreate();
    }
    if (!s_ctx.lock || (!cfg->ble_only_mode && (!s_ctx.tx_queue || !s_ctx.ws_events))) {
        echobean_streamer_deinit();
        return -1;
    }

    if (cfg->shared_i2c_bus != NULL) {
        s_ctx.i2c_bus = (i2c_master_bus_handle_t)cfg->shared_i2c_bus;
        s_ctx.owns_i2c_bus = false;
    }

    if (cfg->init_audio_hw) {
        if (init_standalone_audio_hw() != ESP_OK) {
            echobean_streamer_deinit();
            return -1;
        }
    }

    echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
    s_ctx.initialized = true;
    notify_status(ECHOBEAN_STATE_IDLE, NULL);
    return 0;
}

int echobean_streamer_update_endpoint_ex(
    const char *host,
    uint16_t port,
    bool use_tls,
    const char *auth_token)
{
    if (!s_ctx.initialized) {
        return -1;
    }
    xSemaphoreTake(s_ctx.lock, portMAX_DELAY);
    if (host && host[0] != '\0') {
        snprintf(s_ctx.host_buf, sizeof(s_ctx.host_buf), "%s", host);
        s_ctx.cfg.host = s_ctx.host_buf;
    }
    if (port > 0) {
        s_ctx.cfg.port = port;
    }
    s_ctx.use_tls = use_tls;
    s_ctx.cfg.use_tls = use_tls;
    if (auth_token != NULL) {
        snprintf(s_ctx.token_buf, sizeof(s_ctx.token_buf), "%s", auth_token);
        s_ctx.cfg.auth_token = s_ctx.token_buf;
    }
    xSemaphoreGive(s_ctx.lock);
    ESP_LOGI(TAG, "Endpoint updated -> %s://%s:%u",
             s_ctx.use_tls ? "https" : "http",
             s_ctx.host_buf,
             (unsigned)s_ctx.cfg.port);
    return 0;
}

int echobean_streamer_update_endpoint(const char *host, uint16_t port, const char *auth_token)
{
    return echobean_streamer_update_endpoint_ex(host, port, false, auth_token);
}

int echobean_streamer_register_device(int battery_pct)
{
    if (!s_ctx.initialized) {
        return -1;
    }
    if (battery_pct >= 0 && battery_pct <= 100) {
        s_ctx.last_battery_pct = battery_pct;
    }
    char ip_str[32];
    get_sta_ip_str(ip_str, sizeof(ip_str));
    char body[384];
    if (echobean_build_register_json(body, sizeof(body), &s_ctx.cfg, battery_pct, ip_str) < 0) {
        return -1;
    }
    return post_json_endpoint("/api/devices/register", body);
}

int echobean_streamer_send_heartbeat(int battery_pct)
{
    if (!s_ctx.initialized) {
        return -1;
    }
    if (battery_pct >= 0 && battery_pct <= 100) {
        s_ctx.last_battery_pct = battery_pct;
    }
    char ip_str[32];
    get_sta_ip_str(ip_str, sizeof(ip_str));
    char path[96];
    snprintf(path, sizeof(path), "/api/devices/%s/heartbeat", s_ctx.device_id_buf);
    char body[256];
    if (echobean_build_heartbeat_json(body, sizeof(body), &s_ctx.cfg, battery_pct, ip_str) < 0) {
        return -1;
    }
    return post_json_endpoint(path, body);
}

int echobean_streamer_start(void)
{
    if (!s_ctx.initialized || s_ctx.cfg.ble_only_mode || !s_ctx.tx_queue || !s_ctx.ws_events) {
        return -1;
    }
    if (s_ctx.recording) {
        return 0;
    }
    if (!endpoint_is_resolved()) {
        ESP_LOGW(TAG, "Cannot start stream: Echooooo server IP not resolved yet");
        notify_status(ECHOBEAN_STATE_ERROR, "NO MAC IP");
        return -1;
    }

    notify_status(ECHOBEAN_STATE_CONNECTING, NULL);
    xQueueReset(s_ctx.tx_queue);
    xEventGroupClearBits(s_ctx.ws_events, WS_CONNECTED_BIT | WS_CLOSED_BIT);

    s_ctx.stop_requested = false;
    s_ctx.flush_requested = false;
    s_ctx.pcm_fill = 0;
    s_ctx.chunk_bytes_sent = 0;
    echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
    generate_session_id(s_ctx.session_id, sizeof(s_ctx.session_id));

    int bat = s_ctx.last_battery_pct;
    (void)echobean_cw2017_read_soc(NULL, &bat, NULL);

    char ws_uri[256];
    const char *ws_scheme = s_ctx.use_tls ? "wss" : "ws";
    if (echobean_build_endpoint_url(
            ws_uri,
            sizeof(ws_uri),
            ws_scheme,
            s_ctx.host_buf,
            s_ctx.cfg.port,
            "/ws/ingest/stream") < 0) {
        notify_status(ECHOBEAN_STATE_ERROR, NULL);
        return -1;
    }
    char hdr_buf[96] = {0};
    if (s_ctx.token_buf[0] != '\0') {
        snprintf(hdr_buf, sizeof(hdr_buf), "X-Device-Token: %s\r\n", s_ctx.token_buf);
    }

    esp_websocket_client_config_t ws_cfg = {
        .uri = ws_uri,
        .headers = (hdr_buf[0] != '\0') ? hdr_buf : NULL,
        .buffer_size = 2048,
        .task_stack = 4096,
        .reconnect_timeout_ms = 3000,
        .network_timeout_ms = 5000,
#ifdef CONFIG_MBEDTLS_CERTIFICATE_BUNDLE
        .crt_bundle_attach = s_ctx.use_tls ? esp_crt_bundle_attach : NULL,
#endif
    };
    s_ctx.ws_client = esp_websocket_client_init(&ws_cfg);
    if (!s_ctx.ws_client) {
        notify_status(ECHOBEAN_STATE_ERROR, NULL);
        return -1;
    }
    esp_websocket_register_events(s_ctx.ws_client, WEBSOCKET_EVENT_ANY, ws_event_handler, NULL);
    if (esp_websocket_client_start(s_ctx.ws_client) != ESP_OK) {
        esp_websocket_client_destroy(s_ctx.ws_client);
        s_ctx.ws_client = NULL;
        notify_status(ECHOBEAN_STATE_ERROR, NULL);
        return -1;
    }

    EventBits_t bits = xEventGroupWaitBits(
        s_ctx.ws_events,
        WS_CONNECTED_BIT,
        pdFALSE,
        pdFALSE,
        pdMS_TO_TICKS(5000));
    if ((bits & WS_CONNECTED_BIT) == 0) {
        ESP_LOGE(TAG, "Timed out connecting to %s", ws_uri);
        esp_websocket_client_stop(s_ctx.ws_client);
        esp_websocket_client_destroy(s_ctx.ws_client);
        s_ctx.ws_client = NULL;
        notify_status(ECHOBEAN_STATE_ERROR, NULL);
        return -1;
    }

    char start_json[384];
    int n = echobean_build_start_frame_json(start_json, sizeof(start_json), &s_ctx.cfg, s_ctx.session_id, bat);
    if (n <= 0 || esp_websocket_client_send_text(s_ctx.ws_client, start_json, n, pdMS_TO_TICKS(2000)) < 0) {
        esp_websocket_client_stop(s_ctx.ws_client);
        esp_websocket_client_destroy(s_ctx.ws_client);
        s_ctx.ws_client = NULL;
        notify_status(ECHOBEAN_STATE_ERROR, NULL);
        return -1;
    }

    s_ctx.offline_recording = false;
    s_ctx.recording = true;
    xTaskCreate(ws_tx_task_fn, "eb_ws_tx", 4096, NULL, 5, &s_ctx.ws_tx_task);
    if (s_ctx.cfg.init_audio_hw) {
        xTaskCreate(audio_capture_task_fn, "eb_audio", 4096, NULL, 6, &s_ctx.audio_task);
    }

    notify_status(ECHOBEAN_STATE_RECORDING, NULL);
    ESP_LOGI(TAG, "Streaming started (%s, 120ms micro-frames, 0 PSRAM)", s_ctx.cfg.use_adpcm ? "adpcm" : "pcm16");
    return 0;
}

int echobean_streamer_start_offline(void)
{
    if (!s_ctx.initialized) {
        return -1;
    }
    if (s_ctx.recording) {
        return 0;
    }
    if (echobean_offline_begin_slot(false) != ECHOBEAN_OFFLINE_OK) {
        ESP_LOGE(TAG, "Failed to open offline flash slot");
        notify_status(ECHOBEAN_STATE_ERROR, "FLASH ERR");
        return -1;
    }

    s_ctx.stop_requested = false;
    s_ctx.flush_requested = false;
    s_ctx.pcm_fill = 0;
    s_ctx.chunk_bytes_sent = 0;
    echobean_ima_adpcm_reset(&s_ctx.adpcm_state);

    s_ctx.offline_recording = true;
    s_ctx.ble_recording = false;
    s_ctx.recording = true;
    if (s_ctx.cfg.init_audio_hw) {
        if (xTaskCreate(audio_capture_task_fn, "eb_audio", 4096, NULL, 6, &s_ctx.audio_task) != pdPASS) {
            s_ctx.audio_task = NULL;
            s_ctx.recording = false;
            s_ctx.offline_recording = false;
            echobean_offline_abort_slot();
            return -1;
        }
    }

    notify_status(ECHOBEAN_STATE_OFFLINE_RECORDING, NULL);
    ESP_LOGI(TAG, "Offline flash recording started (4:1 IMA-ADPCM, 0 PSRAM)");
    return 0;
}

int echobean_streamer_start_ble_relay(void)
{
    if (!s_ctx.initialized) {
        return -1;
    }
    if (s_ctx.recording) {
        return 0;
    }
    if (!echobean_ble_audio_is_subscribed()) {
        ESP_LOGW(TAG, "Cannot start BLE relay: iPhone not subscribed to Audio Stream");
        return -1;
    }

    s_ctx.stop_requested = false;
    s_ctx.flush_requested = false;
    s_ctx.pcm_fill = 0;
    s_ctx.chunk_bytes_sent = 0;
    s_ctx.ble_seq = 0;
    s_ctx.ble_bytes_sent = 0;
    s_ctx.ble_highlight_active = false;
    s_ctx.ble_start_ms = esp_timer_get_time() / 1000LL;
    echobean_ima_adpcm_reset(&s_ctx.adpcm_state);

    char start_json[96];
    if (echobean_ble_build_session_start_json(start_json, sizeof(start_json), s_ctx.fw_ver_buf) <= 0 ||
        !send_ble_control_json(ECHOBEAN_BLE_PKT_SESSION_START, start_json)) {
        ESP_LOGE(TAG, "Failed to send BLE Session Start (0x02) packet");
        return -1;
    }

    s_ctx.offline_recording = false;
    s_ctx.ble_recording = true;
    s_ctx.recording = true;
    if (s_ctx.cfg.init_audio_hw) {
        if (xTaskCreate(audio_capture_task_fn, "eb_audio", 4096, NULL, 6, &s_ctx.audio_task) != pdPASS) {
            s_ctx.audio_task = NULL;
            s_ctx.recording = false;
            s_ctx.ble_recording = false;
            return -1;
        }
    }

    notify_status(ECHOBEAN_STATE_BLE_RECORDING, NULL);
    ESP_LOGI(TAG, "BLE 5.0 direct audio relay started (20ms self-decoding ADPCM, MTU=%u)",
             (unsigned)echobean_ble_audio_get_mtu());
    return 0;
}

int echobean_streamer_push_pcm16(const int16_t *samples, size_t sample_count)
{
    if (!s_ctx.initialized || !s_ctx.recording || !samples || sample_count == 0) {
        return -1;
    }
    xSemaphoreTake(s_ctx.lock, portMAX_DELAY);
    size_t offset = 0;
    while (offset < sample_count) {
        size_t space = ECHOBEAN_STREAMER_FRAME_SAMPLES - s_ctx.pcm_fill;
        size_t take = sample_count - offset;
        if (take > space) {
            take = space;
        }
        memcpy(s_ctx.pcm_frame + s_ctx.pcm_fill, samples + offset, take * sizeof(int16_t));
        s_ctx.pcm_fill += take;
        offset += take;
        if (s_ctx.pcm_fill >= ECHOBEAN_STREAMER_FRAME_SAMPLES) {
            encode_and_queue_pcm_frame(false);
        }
    }
    xSemaphoreGive(s_ctx.lock);
    return 0;
}

int echobean_streamer_send_highlight(const char *note)
{
    if (!s_ctx.initialized || !s_ctx.recording) {
        return -1;
    }
    if (s_ctx.ble_recording) {
        xSemaphoreTake(s_ctx.lock, portMAX_DELAY);
        s_ctx.ble_highlight_active = true;
        bool ok = send_ble_control_json(ECHOBEAN_BLE_PKT_HIGHLIGHT, NULL);
        xSemaphoreGive(s_ctx.lock);
        return ok ? 0 : -1;
    }
    if (s_ctx.offline_recording) {
        echobean_offline_mark_highlight();
        return 0;
    }
    char json[256];
    int n = echobean_build_highlight_frame_json(json, sizeof(json), note);
    if (n <= 0) {
        return -1;
    }
    return enqueue_packet(WS_PKT_TEXT, json, (size_t)n, pdMS_TO_TICKS(50)) ? 0 : -1;
}

int echobean_streamer_send_flush(void)
{
    if (!s_ctx.initialized || !s_ctx.recording) {
        return -1;
    }
    if (s_ctx.cfg.init_audio_hw) {
        s_ctx.flush_requested = true;
        if (!s_ctx.offline_recording && !s_ctx.ble_recording) {
            notify_status(ECHOBEAN_STATE_SYNCING, NULL);
        }
        return 0;
    }

    xSemaphoreTake(s_ctx.lock, portMAX_DELAY);
    if (s_ctx.pcm_fill > 0) {
        encode_and_queue_pcm_frame(true);
    } else {
        echobean_ima_adpcm_reset(&s_ctx.adpcm_state);
        s_ctx.chunk_bytes_sent = 0;
    }
    bool ok = true;
    if (s_ctx.offline_recording) {
        if (echobean_offline_active_bytes() > 0) {
            (void)echobean_offline_commit_slot();
            ok = (echobean_offline_begin_slot(false) == ECHOBEAN_OFFLINE_OK);
        }
    } else {
        static const char k_flush_cmd[] = "{\"type\":\"flush\"}";
        ok = enqueue_packet(WS_PKT_TEXT, k_flush_cmd, sizeof(k_flush_cmd) - 1U, pdMS_TO_TICKS(50));
    }
    xSemaphoreGive(s_ctx.lock);
    if (ok && !s_ctx.offline_recording) {
        notify_status(ECHOBEAN_STATE_SYNCING, NULL);
    }
    return ok ? 0 : -1;
}

int echobean_streamer_stop(void)
{
    if (!s_ctx.initialized || !s_ctx.recording) {
        return 0;
    }

    bool was_offline = s_ctx.offline_recording;
    bool was_ble = s_ctx.ble_recording;
    if (!was_offline && !was_ble) {
        notify_status(ECHOBEAN_STATE_SYNCING, NULL);
    }
    s_ctx.stop_requested = true;

    for (int i = 0; i < 60 && s_ctx.audio_task != NULL; ++i) {
        vTaskDelay(pdMS_TO_TICKS(25));
    }

    /* Re-check in case BLE recording failed over to offline flash before stop completed */
    was_offline = s_ctx.offline_recording;
    was_ble = s_ctx.ble_recording;

    if (!s_ctx.cfg.init_audio_hw && !was_ble) {
        xSemaphoreTake(s_ctx.lock, portMAX_DELAY);
        if (s_ctx.pcm_fill > 0) {
            encode_and_queue_pcm_frame(true);
        }
        xSemaphoreGive(s_ctx.lock);
    }

    if (was_ble) {
        int64_t now_ms = esp_timer_get_time() / 1000LL;
        uint32_t dur_ms = (now_ms > s_ctx.ble_start_ms) ? (uint32_t)(now_ms - s_ctx.ble_start_ms) : 0U;
        if (echobean_ble_audio_is_subscribed()) {
            char end_json[96];
            if (echobean_ble_build_session_end_json(
                    end_json,
                    sizeof(end_json),
                    s_ctx.ble_highlight_active,
                    s_ctx.ble_bytes_sent,
                    dur_ms) > 0) {
                (void)send_ble_control_json(ECHOBEAN_BLE_PKT_SESSION_END, end_json);
            }
        }
        if (s_ctx.ble_bytes_sent > 0) {
            s_ctx.committed_chunks += 1;
        }
        s_ctx.ble_recording = false;
        s_ctx.ble_highlight_active = false;
        s_ctx.recording = false;
        notify_status(ECHOBEAN_STATE_IDLE, NULL);
        return 0;
    }

    if (was_offline) {
        if (echobean_offline_active_bytes() > 0) {
            (void)echobean_offline_commit_slot();
        } else {
            echobean_offline_abort_slot();
        }
        s_ctx.offline_recording = false;
        s_ctx.recording = false;
        notify_status(ECHOBEAN_STATE_IDLE, NULL);
        return 0;
    }

    static const char k_stop_cmd[] = "{\"type\":\"stop\"}";
    (void)enqueue_packet(WS_PKT_TEXT, k_stop_cmd, sizeof(k_stop_cmd) - 1U, pdMS_TO_TICKS(100));

    for (int i = 0; i < 60 && s_ctx.ws_tx_task != NULL; ++i) {
        vTaskDelay(pdMS_TO_TICKS(25));
    }

    if (s_ctx.ws_client) {
        esp_websocket_client_stop(s_ctx.ws_client);
        esp_websocket_client_destroy(s_ctx.ws_client);
        s_ctx.ws_client = NULL;
    }

    s_ctx.recording = false;
    notify_status(ECHOBEAN_STATE_IDLE, NULL);
    return 0;
}

bool echobean_streamer_is_recording(void)
{
    return s_ctx.recording;
}

bool echobean_streamer_is_offline_recording(void)
{
    return s_ctx.recording && s_ctx.offline_recording;
}

bool echobean_streamer_is_ble_recording(void)
{
    return s_ctx.recording && s_ctx.ble_recording;
}

uint32_t echobean_streamer_get_committed_count(void)
{
    return s_ctx.committed_chunks;
}

int echobean_streamer_upload_offline_slot(int battery_pct)
{
    if (!s_ctx.initialized || s_ctx.recording || !endpoint_is_resolved()) {
        return -1;
    }

    echobean_offline_slot_info_t slot;
    int prc = echobean_offline_peek_oldest(&slot);
    if (prc == ECHOBEAN_OFFLINE_ERR_EMPTY) {
        return 1;
    }
    if (prc != ECHOBEAN_OFFLINE_OK || slot.data_len == 0) {
        return -1;
    }

    char url[256];
    const char *scheme = s_ctx.use_tls ? "https" : "http";
    if (echobean_build_endpoint_url(
            url,
            sizeof(url),
            scheme,
            s_ctx.host_buf,
            s_ctx.cfg.port,
            "/api/ingest/audio?sync=0") < 0) {
        return -1;
    }

    static const char k_boundary[] = "----EchoooooOffline7MA4YWxkTrZu0gW";
    static char prefix[2048];
    static uint8_t read_buf[1024];

    char bat_str[16] = "";
    if (battery_pct >= 0 && battery_pct <= 100) {
        snprintf(bat_str, sizeof(bat_str), "%d", battery_pct);
    }
    uint32_t dur_cs = (slot.sample_rate > 0)
        ? (uint32_t)(((uint64_t)slot.data_len * 200ULL) / (uint64_t)slot.sample_rate)
        : 0U;

    int plen = snprintf(
        prefix,
        sizeof(prefix),
        "--%s\r\nContent-Disposition: form-data; name=\"device_type\"\r\n\r\nesp32\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"device_id\"\r\n\r\n%s\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"device_name\"\r\n\r\n%s\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"firmware_version\"\r\n\r\n%s\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"transport\"\r\n\r\noffline_flash\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"codec\"\r\n\r\nadpcm\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"sample_rate\"\r\n\r\n%lu\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"channels\"\r\n\r\n1\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"session_id\"\r\n\r\noffline_%s\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"seq\"\r\n\r\n%lu\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"chunk_id\"\r\n\r\noffline_%s_s%lu_%08lx\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"duration_sec\"\r\n\r\n%lu.%02lu\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"is_highlight\"\r\n\r\n%s\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"highlight_note\"\r\n\r\n%s\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"battery_pct\"\r\n\r\n%s\r\n"
        "--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"offline_%lu.adpcm\"\r\n"
        "Content-Type: application/octet-stream\r\n\r\n",
        k_boundary,
        k_boundary, s_ctx.device_id_buf,
        k_boundary, s_ctx.device_name_buf,
        k_boundary, s_ctx.fw_ver_buf,
        k_boundary,
        k_boundary,
        k_boundary, (unsigned long)slot.sample_rate,
        k_boundary,
        k_boundary, s_ctx.device_id_buf,
        k_boundary, (unsigned long)slot.seq,
        k_boundary, s_ctx.device_id_buf, (unsigned long)slot.seq, (unsigned long)slot.crc32,
        k_boundary, (unsigned long)(dur_cs / 100U), (unsigned long)(dur_cs % 100U),
        k_boundary, slot.is_highlight ? "true" : "false",
        k_boundary, slot.is_highlight ? "offline_up_key" : "",
        k_boundary, bat_str,
        k_boundary, (unsigned long)slot.seq);

    if (plen <= 0 || (size_t)plen >= sizeof(prefix)) {
        return -1;
    }

    char suffix[64];
    int slen = snprintf(suffix, sizeof(suffix), "\r\n--%s--\r\n", k_boundary);
    if (slen <= 0 || (size_t)slen >= sizeof(suffix)) {
        return -1;
    }

    size_t total_len = (size_t)plen + (size_t)slot.data_len + (size_t)slen;
    char content_type[96];
    snprintf(content_type, sizeof(content_type), "multipart/form-data; boundary=%s", k_boundary);

    esp_http_client_config_t http_cfg = {
        .url = url,
        .method = HTTP_METHOD_POST,
        .timeout_ms = 15000,
#ifdef CONFIG_MBEDTLS_CERTIFICATE_BUNDLE
        .crt_bundle_attach = s_ctx.use_tls ? esp_crt_bundle_attach : NULL,
#endif
    };
    esp_http_client_handle_t client = esp_http_client_init(&http_cfg);
    if (!client) {
        return -1;
    }
    esp_http_client_set_header(client, "Content-Type", content_type);
    if (s_ctx.token_buf[0] != '\0') {
        esp_http_client_set_header(client, "X-Device-Token", s_ctx.token_buf);
    }

    int ret = -1;
    esp_err_t open_err = esp_http_client_open(client, (int)total_len);
    if (open_err != ESP_OK) {
        ESP_LOGW(TAG, "Offline upload open failed (%s) -> %s", esp_err_to_name(open_err), url);
    } else {
        bool write_ok = http_write_all(client, (const uint8_t *)prefix, (size_t)plen);
        size_t offset = 0;
        while (write_ok && offset < slot.data_len) {
            size_t to_read = slot.data_len - offset;
            if (to_read > sizeof(read_buf)) {
                to_read = sizeof(read_buf);
            }
            int got = echobean_offline_read_chunk(slot.slot_index, offset, read_buf, to_read);
            if (got <= 0) {
                write_ok = false;
                break;
            }
            write_ok = http_write_all(client, read_buf, (size_t)got);
            offset += (size_t)got;
        }
        if (write_ok) {
            write_ok = http_write_all(client, (const uint8_t *)suffix, (size_t)slen);
        }
        if (!write_ok) {
            ESP_LOGW(TAG, "Offline upload write aborted for seq=%lu -> %s", (unsigned long)slot.seq, url);
        } else {
            (void)esp_http_client_fetch_headers(client);
            int status = esp_http_client_get_status_code(client);
            char drain[128];
            while (esp_http_client_read(client, drain, sizeof(drain)) > 0) {
                /* discard response body */
            }
            if (status >= 200 && status < 300) {
                ret = 0;
            } else {
                ESP_LOGW(TAG, "Offline upload HTTP %d for seq=%lu", status, (unsigned long)slot.seq);
                ret = -status;
            }
        }
        esp_http_client_close(client);
    }
    esp_http_client_cleanup(client);

    if (ret == 0) {
        (void)echobean_offline_pop_if_seq(slot.seq);
        s_ctx.committed_chunks += 1;
        ESP_LOGI(
            TAG,
            "Drained offline slot seq=%lu (%lu B, hl=%d), remaining=%u",
            (unsigned long)slot.seq,
            (unsigned long)slot.data_len,
            slot.is_highlight ? 1 : 0,
            (unsigned)echobean_offline_pending_count());
    }
    return ret;
}

void echobean_streamer_request_ble_drain_abort(void)
{
    s_ctx.ble_drain_abort = true;
}

int echobean_streamer_drain_offline_slot_ble(void)
{
    if (!s_ctx.initialized || s_ctx.recording || !echobean_ble_audio_is_subscribed()) {
        return -1;
    }

    s_ctx.ble_drain_abort = false;

    /* Give NimBLE client up to 600ms to finish MTU=247 negotiation before slicing packets */
    for (int wait_i = 0; wait_i < 60 && echobean_ble_audio_is_subscribed() && !s_ctx.ble_drain_abort; ++wait_i) {
        if (echobean_ble_audio_get_mtu() > 23) {
            break;
        }
        vTaskDelay(pdMS_TO_TICKS(10));
    }
    if (!echobean_ble_audio_is_subscribed() || s_ctx.ble_drain_abort) {
        return -1;
    }

    echobean_offline_slot_info_t slot;
    int prc = echobean_offline_peek_oldest(&slot);
    if (prc == ECHOBEAN_OFFLINE_ERR_EMPTY) {
        return 1;
    }
    if (prc != ECHOBEAN_OFFLINE_OK || slot.data_len == 0) {
        return -1;
    }

    uint16_t seq = 0;
    uint8_t base_flags = ECHOBEAN_BLE_FLAG_ADPCM_16K |
                         (slot.is_highlight ? ECHOBEAN_BLE_FLAG_HIGHLIGHT : 0U);
    uint8_t pkt[ECHOBEAN_BLE_MAX_PKT_BYTES];

    char start_json[160];
    int slen = echobean_ble_build_offline_start_json(
        start_json,
        sizeof(start_json),
        s_ctx.fw_ver_buf,
        slot.seq,
        slot.crc32);
    if (slen <= 0) {
        return -1;
    }
    size_t plen = echobean_ble_pack_control_pkt(
        ECHOBEAN_BLE_PKT_SESSION_START,
        seq++,
        base_flags,
        (const uint8_t *)start_json,
        (size_t)slen,
        pkt,
        sizeof(pkt));
    if (plen == 0 || echobean_ble_audio_send_packet(pkt, plen, 10) != 0) {
        return -1;
    }

    size_t max_notify = echobean_ble_audio_max_notify_len();
    size_t slice_bytes = (max_notify > (ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES))
        ? (max_notify - (ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES))
        : 12U;
    if (slice_bytes > ECHOBEAN_BLE_AUDIO_ADPCM_BYTES) {
        slice_bytes = ECHOBEAN_BLE_AUDIO_ADPCM_BYTES;
    }

    uint8_t adpcm_chunk[ECHOBEAN_BLE_AUDIO_ADPCM_BYTES];
    echobean_ima_adpcm_state_t adpcm_st;
    echobean_ima_adpcm_reset(&adpcm_st);

    TickType_t tx_delay = pdMS_TO_TICKS((max_notify >= 180U) ? 6U : 10U);
    size_t offset = 0;
    bool aborted = false;
    while (offset < slot.data_len) {
        if (!echobean_ble_audio_is_subscribed() || s_ctx.ble_drain_abort) {
            aborted = true;
            break;
        }
        size_t to_read = slot.data_len - offset;
        if (to_read > slice_bytes) {
            to_read = slice_bytes;
        }
        int got = echobean_offline_read_chunk(slot.slot_index, offset, adpcm_chunk, to_read);
        if (got <= 0) {
            aborted = true;
            break;
        }
        int16_t pred_before = (int16_t)adpcm_st.predictor;
        uint8_t idx_before = (uint8_t)adpcm_st.step_index;
        size_t flen = echobean_ble_pack_preencoded_audio_frame(
            pred_before,
            idx_before,
            seq++,
            slot.is_highlight,
            adpcm_chunk,
            (size_t)got,
            pkt,
            sizeof(pkt));
        if (flen == 0 || echobean_ble_audio_send_packet(pkt, flen, 15) != 0) {
            aborted = true;
            break;
        }
        /* Advance ADPCM state so the next packet carries its exact self-decoding header */
        (void)echobean_ima_adpcm_decode(&adpcm_st, adpcm_chunk, (size_t)got, NULL, 0);
        offset += (size_t)got;
        vTaskDelay(tx_delay);
    }

    if (aborted) {
        if (echobean_ble_audio_is_subscribed()) {
            char abort_json[96];
            int alen = echobean_ble_build_session_end_aborted_json(abort_json, sizeof(abort_json));
            if (alen > 0) {
                plen = echobean_ble_pack_control_pkt(
                    ECHOBEAN_BLE_PKT_SESSION_END,
                    seq++,
                    base_flags,
                    (const uint8_t *)abort_json,
                    (size_t)alen,
                    pkt,
                    sizeof(pkt));
                if (plen > 0) {
                    (void)echobean_ble_audio_send_packet(pkt, plen, 6);
                }
            }
        }
        ESP_LOGW(TAG, "Aborted BLE offline drain for seq=%lu at offset %lu/%lu",
                 (unsigned long)slot.seq, (unsigned long)offset, (unsigned long)slot.data_len);
        return -1;
    }

    uint32_t dur_ms = (slot.sample_rate > 0)
        ? (uint32_t)(((uint64_t)slot.data_len * 2000ULL) / (uint64_t)slot.sample_rate)
        : 0U;
    char end_json[96];
    int elen = echobean_ble_build_session_end_json(
        end_json,
        sizeof(end_json),
        slot.is_highlight,
        slot.data_len,
        dur_ms);
    if (elen <= 0) {
        return -1;
    }
    plen = echobean_ble_pack_control_pkt(
        ECHOBEAN_BLE_PKT_SESSION_END,
        seq++,
        base_flags,
        (const uint8_t *)end_json,
        (size_t)elen,
        pkt,
        sizeof(pkt));
    if (plen == 0 || echobean_ble_audio_send_packet(pkt, plen, 10) != 0) {
        return -1;
    }

    (void)echobean_offline_pop_if_seq(slot.seq);
    s_ctx.committed_chunks += 1;
    ESP_LOGI(
        TAG,
        "Drained offline slot seq=%lu over BLE (%lu B, hl=%d), remaining=%u",
        (unsigned long)slot.seq,
        (unsigned long)slot.data_len,
        slot.is_highlight ? 1 : 0,
        (unsigned)echobean_offline_pending_count());
    return 0;
}

void echobean_streamer_deinit(void)
{
    if (s_ctx.recording) {
        echobean_streamer_stop();
    }
    if (s_ctx.codec_dev) {
        esp_codec_dev_close(s_ctx.codec_dev);
        esp_codec_dev_delete(s_ctx.codec_dev);
        s_ctx.codec_dev = NULL;
    }
    if (s_ctx.i2s_rx_chan) {
        i2s_channel_disable(s_ctx.i2s_rx_chan);
        i2s_del_channel(s_ctx.i2s_rx_chan);
        s_ctx.i2s_rx_chan = NULL;
    }
    if (s_ctx.owns_i2c_bus && s_ctx.i2c_bus) {
        if (s_cw2017_dev && s_cw2017_bus == s_ctx.i2c_bus) {
            i2c_master_bus_rm_device(s_cw2017_dev);
            s_cw2017_dev = NULL;
            s_cw2017_bus = NULL;
        }
        i2c_del_master_bus(s_ctx.i2c_bus);
        s_ctx.i2c_bus = NULL;
    }
    if (s_ctx.tx_queue) {
        vQueueDelete(s_ctx.tx_queue);
        s_ctx.tx_queue = NULL;
    }
    if (s_ctx.ws_events) {
        vEventGroupDelete(s_ctx.ws_events);
        s_ctx.ws_events = NULL;
    }
    if (s_ctx.lock) {
        vSemaphoreDelete(s_ctx.lock);
        s_ctx.lock = NULL;
    }
    s_ctx.initialized = false;
}

#else /* Host syntax-check / unit-test build (non-ESP_PLATFORM) */

int echobean_cw2017_read_soc(void *i2c_bus_handle, int *out_soc_pct, float *out_vcell_mv)
{
    (void)i2c_bus_handle;
    (void)out_soc_pct;
    (void)out_vcell_mv;
    return -1;
}

int echobean_streamer_init(const echobean_streamer_config_t *cfg)
{
    (void)cfg;
    return -1;
}

int echobean_streamer_update_endpoint(const char *host, uint16_t port, const char *auth_token)
{
    (void)host;
    (void)port;
    (void)auth_token;
    return -1;
}

int echobean_streamer_update_endpoint_ex(
    const char *host,
    uint16_t port,
    bool use_tls,
    const char *auth_token)
{
    (void)host;
    (void)port;
    (void)use_tls;
    (void)auth_token;
    return -1;
}
int echobean_streamer_start(void) { return -1; }
int echobean_streamer_start_offline(void) { return -1; }
int echobean_streamer_start_ble_relay(void) { return -1; }
int echobean_streamer_stop(void) { return -1; }
int echobean_streamer_send_highlight(const char *note) { (void)note; return -1; }
int echobean_streamer_send_flush(void) { return -1; }
bool echobean_streamer_is_recording(void) { return false; }
bool echobean_streamer_is_offline_recording(void) { return false; }
bool echobean_streamer_is_ble_recording(void) { return false; }
uint32_t echobean_streamer_get_committed_count(void) { return 0; }
int echobean_streamer_upload_offline_slot(int battery_pct) { (void)battery_pct; return -1; }
int echobean_streamer_drain_offline_slot_ble(void) { return -1; }
void echobean_streamer_request_ble_drain_abort(void) {}
int echobean_streamer_push_pcm16(const int16_t *samples, size_t sample_count) { (void)samples; (void)sample_count; return -1; }
int echobean_streamer_register_device(int battery_pct) { (void)battery_pct; return -1; }
int echobean_streamer_send_heartbeat(int battery_pct) { (void)battery_pct; return -1; }
void echobean_streamer_deinit(void) {}

#endif /* ESP_PLATFORM */
