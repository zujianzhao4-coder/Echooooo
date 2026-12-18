#include "echobean_ble_audio.h"

#include <stdio.h>
#include <string.h>

/* ============================================================================
 * Portable Pure-C Packet Framing & Control Command Parsing (host-testable)
 * ============================================================================ */

static void write_u16_le(uint8_t *dst, uint16_t v)
{
    dst[0] = (uint8_t)(v & 0xFFU);
    dst[1] = (uint8_t)((v >> 8) & 0xFFU);
}

static uint16_t read_u16_le(const uint8_t *src)
{
    return (uint16_t)((uint16_t)src[0] | ((uint16_t)src[1] << 8));
}

size_t echobean_ble_pack_audio_frame(
    echobean_ima_adpcm_state_t *state,
    uint16_t seq,
    bool is_highlight,
    const int16_t *pcm,
    size_t sample_count,
    uint8_t *out_pkt,
    size_t out_cap)
{
    if (!state || !pcm || !out_pkt || sample_count == 0 || (sample_count & 1U) != 0) {
        return 0;
    }
    size_t adpcm_bytes = sample_count / 2U;
    size_t total_len = ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES + adpcm_bytes;
    if (out_cap < total_len) {
        return 0;
    }

    /* Guarantee clean byte-aligned self-decoding boundary */
    state->has_pending_nibble = false;
    state->pending_nibble = 0;

    int32_t pred = state->predictor;
    if (pred > 32767) {
        pred = 32767;
    } else if (pred < -32768) {
        pred = -32768;
    }
    int32_t step_idx = state->step_index;
    if (step_idx < 0) {
        step_idx = 0;
    } else if (step_idx > 88) {
        step_idx = 88;
    }
    state->predictor = pred;
    state->step_index = step_idx;

    uint8_t flags = ECHOBEAN_BLE_FLAG_ADPCM_16K | (is_highlight ? ECHOBEAN_BLE_FLAG_HIGHLIGHT : 0U);
    out_pkt[0] = (uint8_t)ECHOBEAN_BLE_PKT_AUDIO_FRAME;
    write_u16_le(out_pkt + 1, seq);
    out_pkt[3] = flags;

    /* 4-byte IMA-ADPCM state header captured BEFORE encoding these samples */
    write_u16_le(out_pkt + 4, (uint16_t)(int16_t)pred);
    out_pkt[6] = (uint8_t)step_idx;
    out_pkt[7] = 0U;

    size_t encoded = echobean_ima_adpcm_encode(
        state,
        pcm,
        sample_count,
        out_pkt + ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES,
        adpcm_bytes);
    if (encoded != adpcm_bytes) {
        return 0;
    }
    return total_len;
}

size_t echobean_ble_pack_preencoded_audio_frame(
    int16_t predictor,
    uint8_t step_index,
    uint16_t seq,
    bool is_highlight,
    const uint8_t *adpcm_data,
    size_t adpcm_len,
    uint8_t *out_pkt,
    size_t out_cap)
{
    if (!adpcm_data || adpcm_len == 0 || !out_pkt) {
        return 0;
    }
    size_t total_len = ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES + adpcm_len;
    if (out_cap < total_len) {
        return 0;
    }
    if (step_index > 88U) {
        step_index = 88U;
    }

    uint8_t flags = ECHOBEAN_BLE_FLAG_ADPCM_16K | (is_highlight ? ECHOBEAN_BLE_FLAG_HIGHLIGHT : 0U);
    out_pkt[0] = (uint8_t)ECHOBEAN_BLE_PKT_AUDIO_FRAME;
    write_u16_le(out_pkt + 1, seq);
    out_pkt[3] = flags;
    write_u16_le(out_pkt + 4, (uint16_t)predictor);
    out_pkt[6] = step_index;
    out_pkt[7] = 0U;
    memcpy(out_pkt + 8, adpcm_data, adpcm_len);
    return total_len;
}

size_t echobean_ble_decode_audio_frame(
    const uint8_t *pkt,
    size_t pkt_len,
    uint16_t *out_seq,
    uint8_t *out_flags,
    int16_t *out_pcm,
    size_t out_pcm_cap)
{
    if (!pkt || pkt_len <= (ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES)) {
        return 0;
    }
    if (pkt[0] != ECHOBEAN_BLE_PKT_AUDIO_FRAME) {
        return 0;
    }
    size_t adpcm_len = pkt_len - (ECHOBEAN_BLE_PKT_HEADER_BYTES + ECHOBEAN_BLE_ADPCM_HEADER_BYTES);
    size_t sample_count = adpcm_len * 2U;
    if (out_pcm && out_pcm_cap < sample_count) {
        return 0;
    }
    if (out_seq) {
        *out_seq = read_u16_le(pkt + 1);
    }
    if (out_flags) {
        *out_flags = pkt[3];
    }

    echobean_ima_adpcm_state_t st;
    echobean_ima_adpcm_reset(&st);
    st.predictor = (int16_t)read_u16_le(pkt + 4);
    st.step_index = (pkt[6] <= 88U) ? (int32_t)pkt[6] : 88;

    return echobean_ima_adpcm_decode(&st, pkt + 8, adpcm_len, out_pcm, out_pcm_cap);
}

size_t echobean_ble_pack_control_pkt(
    uint8_t pkt_type,
    uint16_t seq,
    uint8_t flags,
    const uint8_t *payload,
    size_t payload_len,
    uint8_t *out_pkt,
    size_t out_cap)
{
    if (!out_pkt) {
        return 0;
    }
    if (pkt_type != ECHOBEAN_BLE_PKT_SESSION_START &&
        pkt_type != ECHOBEAN_BLE_PKT_SESSION_END &&
        pkt_type != ECHOBEAN_BLE_PKT_HIGHLIGHT) {
        return 0;
    }
    if (payload_len > 0 && !payload) {
        return 0;
    }
    size_t total_len = ECHOBEAN_BLE_PKT_HEADER_BYTES + payload_len;
    if (out_cap < total_len) {
        return 0;
    }

    out_pkt[0] = pkt_type;
    write_u16_le(out_pkt + 1, seq);
    out_pkt[3] = flags;
    if (payload_len > 0) {
        memcpy(out_pkt + ECHOBEAN_BLE_PKT_HEADER_BYTES, payload, payload_len);
    }
    return total_len;
}

echobean_ble_ctrl_cmd_t echobean_ble_parse_control_cmd(const char *data, size_t len)
{
    if (!data || len == 0) {
        return ECHOBEAN_BLE_CMD_UNKNOWN;
    }
    if (len > ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES) {
        len = ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES;
    }

    /* Scan directly over [data, end) without stack-allocating a 769 B buffer on NimBLE host task */
    int depth = 0;
    const char *p = data;
    const char *end = data + len;
    while (p < end && *p != '\0') {
        if (*p == '{' || *p == '[') {
            depth++;
            p++;
        } else if (*p == '}' || *p == ']') {
            if (depth > 0) {
                depth--;
            }
            p++;
        } else if (*p == '"') {
            p++;
            const char *key_start = p;
            bool has_escape = false;
            while (p < end && *p != '\0' && *p != '"') {
                if (*p == '\\' && (p + 1) < end && p[1] != '\0') {
                    has_escape = true;
                    p += 2;
                } else {
                    p++;
                }
            }
            size_t klen = (size_t)(p - key_start);
            if (p < end && *p == '"') {
                p++;
            }
            if (depth == 1 && !has_escape && klen == 3U && strncmp(key_start, "cmd", 3) == 0) {
                const char *q = p;
                while (q < end && (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n')) {
                    q++;
                }
                if (q < end && *q == ':') {
                    q++;
                    while (q < end && (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n')) {
                        q++;
                    }
                    if (q < end && *q == '"') {
                        q++;
                        const char *val_start = q;
                        while (q < end && *q != '\0' && *q != '"') {
                            q++;
                        }
                        if (q < end && *q == '"') {
                            size_t vlen = (size_t)(q - val_start);
                            if (vlen == 5 && strncmp(val_start, "start", 5) == 0) {
                                return ECHOBEAN_BLE_CMD_START;
                            }
                            if (vlen == 4 && strncmp(val_start, "stop", 4) == 0) {
                                return ECHOBEAN_BLE_CMD_STOP;
                            }
                            if (vlen == 9 && strncmp(val_start, "highlight", 9) == 0) {
                                return ECHOBEAN_BLE_CMD_HIGHLIGHT;
                            }
                            if (vlen == 6 && strncmp(val_start, "status", 6) == 0) {
                                return ECHOBEAN_BLE_CMD_STATUS;
                            }
                            if (vlen == 9 && strncmp(val_start, "wifi_mode", 9) == 0) {
                                return ECHOBEAN_BLE_CMD_WIFI_MODE;
                            }
                            if (vlen == 5 && strncmp(val_start, "drain", 5) == 0) {
                                return ECHOBEAN_BLE_CMD_DRAIN;
                            }
                            if (vlen == 10 && strncmp(val_start, "set_config", 10) == 0) {
                                return ECHOBEAN_BLE_CMD_SET_CONFIG;
                            }
                        }
                    }
                    return ECHOBEAN_BLE_CMD_UNKNOWN;
                }
            }
        } else {
            p++;
        }
    }
    return ECHOBEAN_BLE_CMD_UNKNOWN;
}

void echobean_ble_ctrl_reasm_reset(echobean_ble_ctrl_reasm_t *r)
{
    if (!r) {
        return;
    }
    memset(r, 0, sizeof(*r));
}

int echobean_ble_ctrl_reasm_feed(
    echobean_ble_ctrl_reasm_t *r,
    const char *chunk,
    size_t chunk_len,
    int64_t now_ms,
    char *out_json,
    size_t out_cap,
    size_t *out_len)
{
    if (out_len) {
        *out_len = 0;
    }
    if (out_json && out_cap > 0) {
        out_json[0] = '\0';
    }
    if (!r || (!chunk && chunk_len > 0) || !out_json || out_cap == 0) {
        return -1;
    }
    if (chunk_len == 0) {
        return 0;
    }

    if (r->len > 0 && r->last_chunk_ms > 0 && now_ms >= r->last_chunk_ms &&
        (uint64_t)(now_ms - r->last_chunk_ms) > (uint64_t)ECHOBEAN_BLE_CTRL_REASM_TIMEOUT_MS) {
        echobean_ble_ctrl_reasm_reset(r);
    }
    if (chunk_len > ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES) {
        echobean_ble_ctrl_reasm_reset(r);
        return -1;
    }

    r->last_chunk_ms = now_ms;
    for (size_t i = 0; i < chunk_len; ++i) {
        char c = chunk[i];
        if (!r->started_object) {
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                continue;
            }
            if (c != '{') {
                continue;
            }
            r->started_object = true;
            r->brace_depth = 0;
            r->in_string = false;
            r->escape_next = false;
        }

        if (r->len >= ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES) {
            echobean_ble_ctrl_reasm_reset(r);
            return -1;
        }
        r->buf[r->len++] = c;

        if (r->in_string) {
            if (r->escape_next) {
                r->escape_next = false;
            } else if (c == '\\') {
                r->escape_next = true;
            } else if (c == '"') {
                r->in_string = false;
            }
        } else {
            if (c == '"') {
                r->in_string = true;
            } else if (c == '{') {
                r->brace_depth++;
            } else if (c == '}') {
                if (r->brace_depth > 0) {
                    r->brace_depth--;
                }
                if (r->brace_depth == 0) {
                    if (r->len >= out_cap) {
                        echobean_ble_ctrl_reasm_reset(r);
                        return -1;
                    }
                    memcpy(out_json, r->buf, r->len);
                    out_json[r->len] = '\0';
                    if (out_len) {
                        *out_len = r->len;
                    }
                    echobean_ble_ctrl_reasm_reset(r);
                    return 1;
                }
            }
        }
    }
    return 0;
}

int echobean_ble_build_session_start_json(char *buf, size_t buf_size, const char *fw_ver)
{
    if (!buf || buf_size == 0) {
        return -1;
    }
    const char *fw = (fw_ver && fw_ver[0] != '\0') ? fw_ver : "1.6.1";
    int n = snprintf(buf, buf_size, "{\"sr\":16000,\"codec\":\"adpcm\",\"fw\":\"%s\"}", fw);
    return (n > 0 && (size_t)n < buf_size) ? n : -1;
}

int echobean_ble_build_offline_start_json(
    char *buf,
    size_t buf_size,
    const char *fw_ver,
    uint32_t seq,
    uint32_t crc32)
{
    if (!buf || buf_size == 0) {
        return -1;
    }
    const char *fw = (fw_ver && fw_ver[0] != '\0') ? fw_ver : "1.6.1";
    int n = snprintf(
        buf,
        buf_size,
        "{\"sr\":16000,\"codec\":\"adpcm\",\"fw\":\"%s\",\"session_id\":\"offline_s%lu\",\"seq\":%lu,\"crc32\":\"%08lx\"}",
        fw,
        (unsigned long)seq,
        (unsigned long)seq,
        (unsigned long)crc32);
    return (n > 0 && (size_t)n < buf_size) ? n : -1;
}

int echobean_ble_build_session_end_json(
    char *buf,
    size_t buf_size,
    bool is_highlight,
    uint32_t bytes_sent,
    uint32_t dur_ms)
{
    if (!buf || buf_size == 0) {
        return -1;
    }
    int n = snprintf(
        buf,
        buf_size,
        "{\"hl\":%d,\"bytes\":%lu,\"dur_ms\":%lu}",
        is_highlight ? 1 : 0,
        (unsigned long)bytes_sent,
        (unsigned long)dur_ms);
    return (n > 0 && (size_t)n < buf_size) ? n : -1;
}

int echobean_ble_build_session_end_aborted_json(char *buf, size_t buf_size)
{
    if (!buf || buf_size == 0) {
        return -1;
    }
    int n = snprintf(buf, buf_size, "{\"hl\":0,\"bytes\":0,\"dur_ms\":0,\"reason\":\"aborted\"}");
    return (n > 0 && (size_t)n < buf_size) ? n : -1;
}

int echobean_ble_build_telemetry_json(
    char *buf,
    size_t buf_size,
    int battery_pct,
    bool is_recording,
    size_t offline_pending,
    const char *fw_ver)
{
    if (!buf || buf_size == 0) {
        return -1;
    }
    int bat = battery_pct;
    if (bat < 0) {
        bat = 0;
    } else if (bat > 100) {
        bat = 100;
    }
    const char *fw = (fw_ver && fw_ver[0] != '\0') ? fw_ver : "1.6.1";
    int n = snprintf(
        buf,
        buf_size,
        "{\"bat\":%d,\"rec\":%s,\"offline\":%u,\"fw\":\"%s\"}",
        bat,
        is_recording ? "true" : "false",
        (unsigned)offline_pending,
        fw);
    return (n > 0 && (size_t)n < buf_size) ? n : -1;
}

/* ============================================================================
 * ESP-IDF v5.5.3 NimBLE GATT Server Implementation (0-PSRAM, Wi-Fi-free mode)
 * ============================================================================ */

#ifdef ESP_PLATFORM

#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#include "esp_err.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "host/ble_att.h"
#include "host/ble_gap.h"
#include "host/ble_gatt.h"
#include "host/ble_hs.h"
#include "host/ble_uuid.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "os/os_mbuf.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"

static const char *TAG = "echobean_ble_audio";

/*
 * 128-bit UUIDs in NimBLE LITTLE-ENDIAN byte order:
 *   Service:   E0B00001-5E4C-4F54-9B7A-EC4000000001
 *   Audio:     E0B00002-5E4C-4F54-9B7A-EC4000000001
 *   Control:   E0B00003-5E4C-4F54-9B7A-EC4000000001
 *   Telemetry: E0B00004-5E4C-4F54-9B7A-EC4000000001
 */
static const ble_uuid128_t k_svc_uuid = BLE_UUID128_INIT(
    0x01, 0x00, 0x00, 0x00, 0x40, 0xEC, 0x7A, 0x9B,
    0x54, 0x4F, 0x4C, 0x5E, 0x01, 0x00, 0xB0, 0xE0);

static const ble_uuid128_t k_chr_audio_uuid = BLE_UUID128_INIT(
    0x01, 0x00, 0x00, 0x00, 0x40, 0xEC, 0x7A, 0x9B,
    0x54, 0x4F, 0x4C, 0x5E, 0x02, 0x00, 0xB0, 0xE0);

static const ble_uuid128_t k_chr_ctrl_uuid = BLE_UUID128_INIT(
    0x01, 0x00, 0x00, 0x00, 0x40, 0xEC, 0x7A, 0x9B,
    0x54, 0x4F, 0x4C, 0x5E, 0x03, 0x00, 0xB0, 0xE0);

static const ble_uuid128_t k_chr_telem_uuid = BLE_UUID128_INIT(
    0x01, 0x00, 0x00, 0x00, 0x40, 0xEC, 0x7A, 0x9B,
    0x54, 0x4F, 0x4C, 0x5E, 0x04, 0x00, 0xB0, 0xE0);

typedef struct {
    bool active;
    bool host_initialized;
    bool host_running;
    uint8_t own_addr_type;
    volatile bool connected;
    volatile bool audio_subscribed;
    volatile bool telem_subscribed;
    volatile uint16_t conn_handle;
    volatile uint16_t mtu;

    uint16_t audio_val_handle;
    uint16_t ctrl_val_handle;
    uint16_t telem_val_handle;

    char fw_ver[24];
    char telem_json[128];
    char pending_cfg_json[ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES + 1U];
    char ctrl_chunk_buf[ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES + 1U];
    char ctrl_full_json[ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES + 1U];
    echobean_ble_ctrl_reasm_t ctrl_reasm;
    volatile bool pending_cfg_ready;

    echobean_ble_state_cb_t state_cb;
    echobean_ble_ctrl_cb_t ctrl_cb;
    void *user_ctx;

    SemaphoreHandle_t host_stopped;
    SemaphoreHandle_t telem_lock;
} ble_audio_ctx_t;

static ble_audio_ctx_t s_ble;

static void notify_ble_state(echobean_ble_state_t state)
{
    if (s_ble.state_cb) {
        s_ble.state_cb(state, s_ble.mtu, s_ble.user_ctx);
    }
}

static int send_telemetry_notify_locked(void)
{
    if (!s_ble.connected || !s_ble.telem_subscribed || s_ble.conn_handle == BLE_HS_CONN_HANDLE_NONE) {
        return 0;
    }
    size_t len = strlen(s_ble.telem_json);
    if (len == 0) {
        return 0;
    }
    struct os_mbuf *om = ble_hs_mbuf_from_flat(s_ble.telem_json, (uint16_t)len);
    if (!om) {
        return -1;
    }
    int rc = ble_gatts_notify_custom(s_ble.conn_handle, s_ble.telem_val_handle, om);
    return (rc == 0) ? 0 : -1;
}

static int gatt_chr_access_cb(
    uint16_t conn_handle,
    uint16_t attr_handle,
    struct ble_gatt_access_ctxt *ctxt,
    void *arg)
{
    (void)conn_handle;
    (void)arg;

    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        if (attr_handle == s_ble.telem_val_handle) {
            char snapshot[128] = {0};
            if (s_ble.telem_lock && xSemaphoreTake(s_ble.telem_lock, pdMS_TO_TICKS(50)) == pdTRUE) {
                snprintf(snapshot, sizeof(snapshot), "%s", s_ble.telem_json);
                xSemaphoreGive(s_ble.telem_lock);
            } else {
                snprintf(snapshot, sizeof(snapshot), "%s", s_ble.telem_json);
            }
            int rc = os_mbuf_append(ctxt->om, snapshot, (uint16_t)strlen(snapshot));
            return (rc == 0) ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
        }
        if (attr_handle == s_ble.audio_val_handle) {
            /* Return 0-byte value on explicit GATT read; live audio is delivered via Notify */
            return 0;
        }
        return BLE_ATT_ERR_UNLIKELY;
    }

    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        if (attr_handle == s_ble.ctrl_val_handle) {
            uint16_t pkt_len = OS_MBUF_PKTLEN(ctxt->om);
            if (pkt_len == 0) {
                return 0;
            }
            if (pkt_len > ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES) {
                ESP_LOGW(TAG, "BLE Control write overflow (%u B > %u B)",
                         (unsigned)pkt_len, (unsigned)ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES);
                echobean_ble_ctrl_reasm_reset(&s_ble.ctrl_reasm);
                return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
            }

            uint16_t copied = 0;
            int rc = ble_hs_mbuf_to_flat(
                ctxt->om,
                s_ble.ctrl_chunk_buf,
                sizeof(s_ble.ctrl_chunk_buf) - 1U,
                &copied);
            if (rc != 0) {
                echobean_ble_ctrl_reasm_reset(&s_ble.ctrl_reasm);
                return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
            }
            s_ble.ctrl_chunk_buf[copied] = '\0';

            size_t full_len = 0;
            int64_t now_ms = esp_timer_get_time() / 1000LL;
            int rrc = echobean_ble_ctrl_reasm_feed(
                &s_ble.ctrl_reasm,
                s_ble.ctrl_chunk_buf,
                copied,
                now_ms,
                s_ble.ctrl_full_json,
                sizeof(s_ble.ctrl_full_json),
                &full_len);
            if (rrc < 0) {
                ESP_LOGW(TAG, "BLE Control JSON reassembly overflow/error (%u B chunk)", (unsigned)copied);
                return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
            }
            if (rrc == 0) {
                ESP_LOGD(TAG, "BLE Control buffered partial chunk (%u B, total=%u B)",
                         (unsigned)copied, (unsigned)s_ble.ctrl_reasm.len);
                return 0;
            }

            echobean_ble_ctrl_cmd_t cmd = echobean_ble_parse_control_cmd(s_ble.ctrl_full_json, full_len);
            ESP_LOGI(TAG, "BLE Control write (%u B reassembled): cmd=%d", (unsigned)full_len, (int)cmd);
            if (cmd == ECHOBEAN_BLE_CMD_SET_CONFIG) {
                if (s_ble.telem_lock && xSemaphoreTake(s_ble.telem_lock, pdMS_TO_TICKS(50)) == pdTRUE) {
                    snprintf(s_ble.pending_cfg_json, sizeof(s_ble.pending_cfg_json), "%s", s_ble.ctrl_full_json);
                    s_ble.pending_cfg_ready = true;
                    xSemaphoreGive(s_ble.telem_lock);
                } else {
                    snprintf(s_ble.pending_cfg_json, sizeof(s_ble.pending_cfg_json), "%s", s_ble.ctrl_full_json);
                    s_ble.pending_cfg_ready = true;
                }
            }
            if (cmd != ECHOBEAN_BLE_CMD_UNKNOWN && s_ble.ctrl_cb) {
                s_ble.ctrl_cb(cmd, s_ble.user_ctx);
            }
            return 0;
        }
        return BLE_ATT_ERR_WRITE_NOT_PERMITTED;
    }

    return BLE_ATT_ERR_UNLIKELY;
}

static const struct ble_gatt_svc_def k_gatt_svcs[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &k_svc_uuid.u,
        .characteristics = (struct ble_gatt_chr_def[]) {
            {
                /* Characteristic 1: Audio Stream (READ | NOTIFY) */
                .uuid = &k_chr_audio_uuid.u,
                .access_cb = gatt_chr_access_cb,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY,
                .val_handle = &s_ble.audio_val_handle,
            },
            {
                /* Characteristic 2: Control (WRITE | WRITE_NO_RSP) */
                .uuid = &k_chr_ctrl_uuid.u,
                .access_cb = gatt_chr_access_cb,
                .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP,
                .val_handle = &s_ble.ctrl_val_handle,
            },
            {
                /* Characteristic 3: Telemetry (READ | NOTIFY) */
                .uuid = &k_chr_telem_uuid.u,
                .access_cb = gatt_chr_access_cb,
                .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY,
                .val_handle = &s_ble.telem_val_handle,
            },
            { 0 },
        },
    },
    { 0 },
};

static int ble_gap_event_cb(struct ble_gap_event *event, void *arg);

static void ble_start_advertising(void)
{
    if (!s_ble.active) {
        return;
    }

    /* Primary ADV_IND (21 bytes <= 31): Flags + Complete 128-bit Service UUID for iOS background scan */
    struct ble_hs_adv_fields fields;
    memset(&fields, 0, sizeof(fields));
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    fields.uuids128 = &k_svc_uuid;
    fields.num_uuids128 = 1;
    fields.uuids128_is_complete = 1;

    int rc = ble_gap_adv_set_fields(&fields);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gap_adv_set_fields failed: %d", rc);
        return;
    }

    /* Scan Response (22 bytes <= 31): Complete Local Name "Echooooo-Passport" + TX Power */
    struct ble_hs_adv_fields rsp;
    memset(&rsp, 0, sizeof(rsp));
    rsp.name = (const uint8_t *)ECHOBEAN_BLE_AUDIO_DEVICE_NAME;
    rsp.name_len = (uint8_t)strlen(ECHOBEAN_BLE_AUDIO_DEVICE_NAME);
    rsp.name_is_complete = 1;
    rsp.tx_pwr_lvl_is_present = 1;
    rsp.tx_pwr_lvl = BLE_HS_ADV_TX_PWR_LVL_AUTO;

    rc = ble_gap_adv_rsp_set_fields(&rsp);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gap_adv_rsp_set_fields failed: %d", rc);
        return;
    }

    struct ble_gap_adv_params adv_params;
    memset(&adv_params, 0, sizeof(adv_params));
    adv_params.conn_mode = BLE_GAP_CONN_MODE_UND;
    adv_params.disc_mode = BLE_GAP_DISC_MODE_GEN;
    adv_params.itvl_min = 48; /* 30 ms (units of 0.625 ms) */
    adv_params.itvl_max = 96; /* 60 ms */

    rc = ble_gap_adv_start(
        s_ble.own_addr_type,
        NULL,
        BLE_HS_FOREVER,
        &adv_params,
        ble_gap_event_cb,
        NULL);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gap_adv_start failed: %d", rc);
        return;
    }

    ESP_LOGI(TAG, "BLE Audio Relay advertising as \"%s\"", ECHOBEAN_BLE_AUDIO_DEVICE_NAME);
    notify_ble_state(ECHOBEAN_BLE_STATE_ADVERTISING);
}

static int ble_gap_event_cb(struct ble_gap_event *event, void *arg)
{
    (void)arg;
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status == 0) {
            s_ble.conn_handle = event->connect.conn_handle;
            s_ble.connected = true;
            s_ble.audio_subscribed = false;
            s_ble.telem_subscribed = false;
            s_ble.mtu = 23;
            echobean_ble_ctrl_reasm_reset(&s_ble.ctrl_reasm);
            ESP_LOGI(TAG, "iPhone connected (handle=%u)", (unsigned)s_ble.conn_handle);

            /* Request low-latency connection interval (15-30ms) compatible with Apple BLE guidelines */
            struct ble_gap_upd_params upd = {
                .itvl_min = 12, /* 15 ms */
                .itvl_max = 24, /* 30 ms */
                .latency = 0,
                .supervision_timeout = 400, /* 4000 ms */
                .min_ce_len = 0,
                .max_ce_len = 0,
            };
            (void)ble_gap_update_params(s_ble.conn_handle, &upd);
            notify_ble_state(ECHOBEAN_BLE_STATE_CONNECTED);
        } else {
            ESP_LOGW(TAG, "BLE connect failed (status=%d), resuming advertising", event->connect.status);
            ble_start_advertising();
        }
        return 0;

    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "iPhone disconnected (reason=%d)", event->disconnect.reason);
        s_ble.connected = false;
        s_ble.audio_subscribed = false;
        s_ble.telem_subscribed = false;
        s_ble.conn_handle = BLE_HS_CONN_HANDLE_NONE;
        s_ble.mtu = 23;
        echobean_ble_ctrl_reasm_reset(&s_ble.ctrl_reasm);
        if (s_ble.active) {
            ble_start_advertising();
        }
        return 0;

    case BLE_GAP_EVENT_ADV_COMPLETE:
        if (s_ble.active && !s_ble.connected) {
            ble_start_advertising();
        }
        return 0;

    case BLE_GAP_EVENT_SUBSCRIBE:
        if (event->subscribe.attr_handle == s_ble.audio_val_handle) {
            s_ble.audio_subscribed = (event->subscribe.cur_notify != 0);
            ESP_LOGI(TAG, "Audio Stream notify=%d", s_ble.audio_subscribed ? 1 : 0);
            notify_ble_state(
                s_ble.audio_subscribed ? ECHOBEAN_BLE_STATE_SUBSCRIBED : ECHOBEAN_BLE_STATE_CONNECTED);
        } else if (event->subscribe.attr_handle == s_ble.telem_val_handle) {
            s_ble.telem_subscribed = (event->subscribe.cur_notify != 0);
            ESP_LOGI(TAG, "Telemetry notify=%d", s_ble.telem_subscribed ? 1 : 0);
            if (s_ble.telem_subscribed && s_ble.telem_lock &&
                xSemaphoreTake(s_ble.telem_lock, pdMS_TO_TICKS(50)) == pdTRUE) {
                (void)send_telemetry_notify_locked();
                xSemaphoreGive(s_ble.telem_lock);
            }
        }
        return 0;

    case BLE_GAP_EVENT_MTU:
        s_ble.mtu = event->mtu.value;
        ESP_LOGI(TAG, "BLE MTU negotiated: %u bytes", (unsigned)s_ble.mtu);
        if (s_ble.audio_subscribed) {
            notify_ble_state(ECHOBEAN_BLE_STATE_SUBSCRIBED);
        } else if (s_ble.connected) {
            notify_ble_state(ECHOBEAN_BLE_STATE_CONNECTED);
        }
        return 0;

    default:
        return 0;
    }
}

static void ble_on_reset(int reason)
{
    ESP_LOGW(TAG, "NimBLE host reset (reason=%d)", reason);
}

static void ble_on_sync(void)
{
    int rc = ble_hs_util_ensure_addr(0);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_hs_util_ensure_addr failed: %d", rc);
        return;
    }
    rc = ble_hs_id_infer_auto(0, &s_ble.own_addr_type);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_hs_id_infer_auto failed: %d", rc);
        return;
    }
    ble_start_advertising();
}

static void ble_host_task(void *param)
{
    (void)param;
    nimble_port_run();
    if (s_ble.host_stopped) {
        xSemaphoreGive(s_ble.host_stopped);
    }
    nimble_port_freertos_deinit();
}

int echobean_ble_audio_start(
    const char *fw_version,
    echobean_ble_state_cb_t state_cb,
    echobean_ble_ctrl_cb_t ctrl_cb,
    void *user_ctx)
{
    if (s_ble.active) {
        return 0;
    }
    memset(&s_ble, 0, sizeof(s_ble));
    s_ble.conn_handle = BLE_HS_CONN_HANDLE_NONE;
    s_ble.mtu = 23;
    s_ble.state_cb = state_cb;
    s_ble.ctrl_cb = ctrl_cb;
    s_ble.user_ctx = user_ctx;
    snprintf(s_ble.fw_ver, sizeof(s_ble.fw_ver), "%s",
             (fw_version && fw_version[0] != '\0') ? fw_version : "1.6.1");
    echobean_ble_build_telemetry_json(s_ble.telem_json, sizeof(s_ble.telem_json), 100, false, 0, s_ble.fw_ver);

    s_ble.host_stopped = xSemaphoreCreateBinary();
    s_ble.telem_lock = xSemaphoreCreateMutex();
    if (!s_ble.host_stopped || !s_ble.telem_lock) {
        echobean_ble_audio_stop();
        return -1;
    }

    esp_err_t err = nimble_port_init();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nimble_port_init failed: %s", esp_err_to_name(err));
        echobean_ble_audio_stop();
        return -1;
    }
    s_ble.host_initialized = true;

    ble_hs_cfg.reset_cb = ble_on_reset;
    ble_hs_cfg.sync_cb = ble_on_sync;
    (void)ble_att_set_preferred_mtu(ECHOBEAN_BLE_AUDIO_PREFERRED_MTU);

    ble_svc_gap_init();
    ble_svc_gatt_init();

    if (ble_gatts_count_cfg(k_gatt_svcs) != 0 || ble_gatts_add_svcs(k_gatt_svcs) != 0) {
        ESP_LOGE(TAG, "Failed to register BLE Audio Relay GATT service");
        echobean_ble_audio_stop();
        return -1;
    }

    if (ble_svc_gap_device_name_set(ECHOBEAN_BLE_AUDIO_DEVICE_NAME) != 0) {
        ESP_LOGW(TAG, "ble_svc_gap_device_name_set failed");
    }

    s_ble.active = true;
    s_ble.host_running = true;
    nimble_port_freertos_init(ble_host_task);
    return 0;
}

void echobean_ble_audio_stop(void)
{
    s_ble.active = false;
    s_ble.connected = false;
    s_ble.audio_subscribed = false;
    s_ble.telem_subscribed = false;
    s_ble.conn_handle = BLE_HS_CONN_HANDLE_NONE;

    if (s_ble.host_initialized) {
        (void)ble_gap_adv_stop();
        bool stopped = !s_ble.host_running;
        if (s_ble.host_running) {
            int rc = nimble_port_stop();
            if (rc == 0 && s_ble.host_stopped) {
                if (xSemaphoreTake(s_ble.host_stopped, pdMS_TO_TICKS(3000)) == pdTRUE) {
                    stopped = true;
                }
            }
            s_ble.host_running = false;
        }
        if (stopped) {
            (void)nimble_port_deinit();
        }
        s_ble.host_initialized = false;
    }

    if (s_ble.host_stopped) {
        vSemaphoreDelete(s_ble.host_stopped);
        s_ble.host_stopped = NULL;
    }
    if (s_ble.telem_lock) {
        vSemaphoreDelete(s_ble.telem_lock);
        s_ble.telem_lock = NULL;
    }
    notify_ble_state(ECHOBEAN_BLE_STATE_STOPPED);
}

bool echobean_ble_audio_is_connected(void)
{
    return s_ble.connected;
}

bool echobean_ble_audio_is_subscribed(void)
{
    return s_ble.connected && s_ble.audio_subscribed;
}

uint16_t echobean_ble_audio_get_mtu(void)
{
    return s_ble.mtu ? s_ble.mtu : 23U;
}

size_t echobean_ble_audio_max_notify_len(void)
{
    uint16_t mtu = echobean_ble_audio_get_mtu();
    if (mtu <= 3U) {
        return 20U;
    }
    size_t max_len = (size_t)(mtu - 3U);
    if (max_len > ECHOBEAN_BLE_MAX_PKT_BYTES) {
        max_len = ECHOBEAN_BLE_MAX_PKT_BYTES;
    }
    return max_len;
}

int echobean_ble_audio_send_packet(const uint8_t *pkt, size_t len, int max_retries)
{
    if (!pkt || len == 0 || !s_ble.connected || !s_ble.audio_subscribed ||
        s_ble.conn_handle == BLE_HS_CONN_HANDLE_NONE) {
        return -1;
    }

    int attempts = (max_retries > 0) ? (max_retries + 1) : 1;
    for (int i = 0; i < attempts; ++i) {
        if (!s_ble.connected || !s_ble.audio_subscribed) {
            return -1;
        }
        struct os_mbuf *om = ble_hs_mbuf_from_flat(pkt, (uint16_t)len);
        if (!om) {
            vTaskDelay(pdMS_TO_TICKS(10));
            continue;
        }
        /* NimBLE ble_gatts_notify_custom ALWAYS takes ownership of om (even on error) */
        int rc = ble_gatts_notify_custom(s_ble.conn_handle, s_ble.audio_val_handle, om);
        if (rc == 0) {
            return 0;
        }
        if (rc == BLE_HS_ENOMEM || rc == BLE_HS_EBUSY) {
            vTaskDelay(pdMS_TO_TICKS(10));
            continue;
        }
        return -1;
    }
    return -1;
}

int echobean_ble_audio_update_telemetry(int battery_pct, bool is_recording, size_t offline_pending)
{
    char next_json[128];
    if (echobean_ble_build_telemetry_json(
            next_json,
            sizeof(next_json),
            battery_pct,
            is_recording,
            offline_pending,
            s_ble.fw_ver) < 0) {
        return -1;
    }

    if (s_ble.telem_lock && xSemaphoreTake(s_ble.telem_lock, pdMS_TO_TICKS(50)) == pdTRUE) {
        snprintf(s_ble.telem_json, sizeof(s_ble.telem_json), "%s", next_json);
        int rc = send_telemetry_notify_locked();
        xSemaphoreGive(s_ble.telem_lock);
        return rc;
    }
    snprintf(s_ble.telem_json, sizeof(s_ble.telem_json), "%s", next_json);
    return 0;
}

bool echobean_ble_audio_consume_pending_config_json(char *out_buf, size_t out_size)
{
    if (!out_buf || out_size == 0 || !s_ble.pending_cfg_ready) {
        return false;
    }
    bool got = false;
    if (s_ble.telem_lock && xSemaphoreTake(s_ble.telem_lock, pdMS_TO_TICKS(50)) == pdTRUE) {
        if (s_ble.pending_cfg_ready && s_ble.pending_cfg_json[0] != '\0') {
            snprintf(out_buf, out_size, "%s", s_ble.pending_cfg_json);
            s_ble.pending_cfg_json[0] = '\0';
            s_ble.pending_cfg_ready = false;
            got = true;
        }
        xSemaphoreGive(s_ble.telem_lock);
    } else if (s_ble.pending_cfg_ready && s_ble.pending_cfg_json[0] != '\0') {
        snprintf(out_buf, out_size, "%s", s_ble.pending_cfg_json);
        s_ble.pending_cfg_json[0] = '\0';
        s_ble.pending_cfg_ready = false;
        got = true;
    }
    return got;
}

#else /* Host unit-test stubs */

int echobean_ble_audio_start(
    const char *fw_version,
    echobean_ble_state_cb_t state_cb,
    echobean_ble_ctrl_cb_t ctrl_cb,
    void *user_ctx)
{
    (void)fw_version;
    (void)state_cb;
    (void)ctrl_cb;
    (void)user_ctx;
    return -1;
}

void echobean_ble_audio_stop(void) {}
bool echobean_ble_audio_is_connected(void) { return false; }
bool echobean_ble_audio_is_subscribed(void) { return false; }
uint16_t echobean_ble_audio_get_mtu(void) { return 23U; }
size_t echobean_ble_audio_max_notify_len(void) { return 20U; }
int echobean_ble_audio_send_packet(const uint8_t *pkt, size_t len, int max_retries)
{
    (void)pkt;
    (void)len;
    (void)max_retries;
    return -1;
}
int echobean_ble_audio_update_telemetry(int battery_pct, bool is_recording, size_t offline_pending)
{
    (void)battery_pct;
    (void)is_recording;
    (void)offline_pending;
    return -1;
}

bool echobean_ble_audio_consume_pending_config_json(char *out_buf, size_t out_size)
{
    (void)out_buf;
    (void)out_size;
    return false;
}

#endif /* ESP_PLATFORM */
