#include "echobean_provisioning.h"
#include "echobean_offline_store.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef ESP_PLATFORM
#include <errno.h>
#include <unistd.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "driver/usb_serial_jtag.h"
#include "driver/usb_serial_jtag_vfs.h"
#include "esp_err.h"
#include "esp_event.h"
#include "esp_http_server.h"
#include "esp_log.h"
#include "esp_mac.h"
#include "esp_netif.h"
#include "esp_system.h"
#include "esp_wifi.h"
#include "lwip/inet.h"
#include "lwip/sockets.h"
#include "mdns.h"
#include "nvs.h"
#include "nvs_flash.h"
#endif

/* ============================================================================
 * Portable Pure-C Helpers
 * ============================================================================ */

static bool ssid_is_valid(const char *ssid)
{
    if (!ssid || ssid[0] == '\0') {
        return false;
    }
    if (strcmp(ssid, "YourWiFiSSID") == 0) {
        return false;
    }
    return true;
}

bool echobean_prov_device_id_is_placeholder(const char *device_id)
{
    if (!device_id) {
        return true;
    }
    while (*device_id != '\0' && isspace((unsigned char)*device_id)) {
        device_id++;
    }
    if (*device_id == '\0') {
        return true;
    }
    if (strcmp(device_id, "folotoy-passport-01") == 0) {
        return true;
    }
    return false;
}

void echobean_prov_format_mac_device_id(const uint8_t mac[6], char *out, size_t out_size)
{
    if (!out || out_size == 0) {
        return;
    }
    if (!mac) {
        snprintf(out, out_size, "folotoy-passport-01");
        return;
    }
    snprintf(
        out,
        out_size,
        "passport-%02x%02x%02x",
        (unsigned)mac[3],
        (unsigned)mac[4],
        (unsigned)mac[5]);
}

#ifndef ESP_PLATFORM
void echobean_prov_default_device_id(char *out, size_t out_size)
{
    if (!out || out_size == 0) {
        return;
    }
    snprintf(out, out_size, "folotoy-passport-01");
}
#endif

bool echobean_prov_has_wifi_creds(const echobean_prov_config_t *cfg)
{
    if (!cfg) {
        return false;
    }
    if (ssid_is_valid(cfg->wifi_ssid)) {
        return true;
    }
    for (int i = 0; i < ECHOBEAN_PROV_BACKUP_WIFI_COUNT; ++i) {
        if (ssid_is_valid(cfg->wifi_backup_ssid[i])) {
            return true;
        }
    }
    return false;
}

size_t echobean_prov_get_wifi_slots(
    const echobean_prov_config_t *cfg,
    const char *out_ssids[ECHOBEAN_PROV_MAX_WIFI_SLOTS],
    const char *out_passes[ECHOBEAN_PROV_MAX_WIFI_SLOTS])
{
    if (!cfg || !out_ssids || !out_passes) {
        return 0;
    }
    const char *cand_ssids[ECHOBEAN_PROV_MAX_WIFI_SLOTS] = {
        cfg->wifi_ssid,
        cfg->wifi_backup_ssid[0],
        cfg->wifi_backup_ssid[1],
    };
    const char *cand_passes[ECHOBEAN_PROV_MAX_WIFI_SLOTS] = {
        cfg->wifi_pass,
        cfg->wifi_backup_pass[0],
        cfg->wifi_backup_pass[1],
    };

    size_t count = 0;
    for (size_t i = 0; i < ECHOBEAN_PROV_MAX_WIFI_SLOTS; ++i) {
        if (!ssid_is_valid(cand_ssids[i])) {
            continue;
        }
        bool dup = false;
        for (size_t j = 0; j < count; ++j) {
            if (strcmp(out_ssids[j], cand_ssids[i]) == 0) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            out_ssids[count] = cand_ssids[i];
            out_passes[count] = cand_passes[i];
            count++;
        }
    }
    return count;
}

static bool ascii_strncasecmp_eq(const char *a, const char *b, size_t n)
{
    for (size_t i = 0; i < n; ++i) {
        if (a[i] == '\0' || b[i] == '\0') {
            return false;
        }
        if (tolower((unsigned char)a[i]) != tolower((unsigned char)b[i])) {
            return false;
        }
    }
    return true;
}

bool echobean_prov_host_is_auto(const echobean_prov_config_t *cfg)
{
    if (!cfg || cfg->server_host[0] == '\0') {
        return true;
    }
    const char *p = cfg->server_host;
    while (*p != '\0' && isspace((unsigned char)*p)) {
        p++;
    }
    if (*p == '\0') {
        return true;
    }
    if (ascii_strncasecmp_eq(p, "auto", 4)) {
        const char *q = p + 4;
        while (*q != '\0' && isspace((unsigned char)*q)) {
            q++;
        }
        if (*q == '\0') {
            return true;
        }
    }
    return false;
}

bool echobean_prov_parse_endpoint_url(
    const char *raw_host,
    uint16_t default_port,
    char *out_host,
    size_t host_sz,
    uint16_t *out_port,
    bool *out_use_tls)
{
    uint16_t eff_default = (default_port > 0) ? default_port : ECHOBEAN_PROV_DEFAULT_PORT;
    if (out_host && host_sz > 0) {
        out_host[0] = '\0';
    }
    if (out_port) {
        *out_port = eff_default;
    }
    if (out_use_tls) {
        *out_use_tls = false;
    }
    if (!raw_host || !out_host || host_sz < 2) {
        return false;
    }

    const char *start = raw_host;
    while (*start != '\0' && isspace((unsigned char)*start)) {
        start++;
    }
    size_t len = strlen(start);
    while (len > 0 && isspace((unsigned char)start[len - 1])) {
        len--;
    }
    if (len == 0) {
        return false;
    }
    if (len == 4 && ascii_strncasecmp_eq(start, "auto", 4)) {
        return false;
    }

    bool use_tls = false;
    uint16_t port = eff_default;
    const char *p = start;
    const char *end = start + len;

    if (len > 8 && ascii_strncasecmp_eq(p, "https://", 8)) {
        use_tls = true;
        port = 443;
        p += 8;
    } else if (len > 6 && ascii_strncasecmp_eq(p, "wss://", 6)) {
        use_tls = true;
        port = 443;
        p += 6;
    } else if (len > 7 && ascii_strncasecmp_eq(p, "http://", 7)) {
        use_tls = false;
        port = 80;
        p += 7;
    } else if (len > 5 && ascii_strncasecmp_eq(p, "ws://", 5)) {
        use_tls = false;
        port = 80;
        p += 5;
    } else if (strstr(p, "://") != NULL) {
        /* Unknown URL scheme */
        return false;
    }

    /* Strip path/query/fragment */
    const char *authority_end = p;
    while (authority_end < end && *authority_end != '/' &&
           *authority_end != '?' && *authority_end != '#') {
        if (isspace((unsigned char)*authority_end)) {
            return false;
        }
        authority_end++;
    }
    if (authority_end <= p) {
        return false;
    }

    /* Split optional :port (last colon in authority) */
    const char *colon = NULL;
    for (const char *c = authority_end; c > p; --c) {
        if (*(c - 1) == ':') {
            colon = c - 1;
            break;
        }
    }

    const char *host_end = authority_end;
    if (colon != NULL) {
        const char *port_str = colon + 1;
        if (port_str >= authority_end) {
            return false;
        }
        unsigned long parsed = 0;
        for (const char *d = port_str; d < authority_end; ++d) {
            if (!isdigit((unsigned char)*d)) {
                return false;
            }
            parsed = parsed * 10UL + (unsigned long)(*d - '0');
            if (parsed > 65535UL) {
                return false;
            }
        }
        if (parsed == 0UL) {
            return false;
        }
        port = (uint16_t)parsed;
        host_end = colon;
    }

    size_t host_len = (size_t)(host_end - p);
    if (host_len == 0 || host_len >= host_sz) {
        return false;
    }
    memcpy(out_host, p, host_len);
    out_host[host_len] = '\0';

    if (out_port) {
        *out_port = port;
    }
    if (out_use_tls) {
        *out_use_tls = use_tls;
    }
    return true;
}

static int hex_val(char c)
{
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

void echobean_prov_url_decode(const char *src, char *dst, size_t dst_size)
{
    if (!dst || dst_size == 0) {
        return;
    }
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t w = 0;
    for (size_t i = 0; src[i] != '\0' && w + 1 < dst_size; ++i) {
        if (src[i] == '+') {
            dst[w++] = ' ';
        } else if (src[i] == '%' && src[i + 1] != '\0' && src[i + 2] != '\0') {
            int hi = hex_val(src[i + 1]);
            int lo = hex_val(src[i + 2]);
            if (hi >= 0 && lo >= 0) {
                dst[w++] = (char)((hi << 4) | lo);
                i += 2;
            } else {
                dst[w++] = src[i];
            }
        } else {
            dst[w++] = src[i];
        }
    }
    dst[w] = '\0';
}

bool echobean_prov_parse_form_field(
    const char *body,
    const char *key,
    char *out,
    size_t out_size)
{
    if (out && out_size > 0) {
        out[0] = '\0';
    }
    if (!body || !key || key[0] == '\0' || !out || out_size == 0) {
        return false;
    }

    size_t key_len = strlen(key);
    const char *p = body;
    while (*p != '\0') {
        const char *amp = strchr(p, '&');
        size_t pair_len = amp ? (size_t)(amp - p) : strlen(p);
        const char *eq = memchr(p, '=', pair_len);
        if (eq) {
            size_t klen = (size_t)(eq - p);
            if (klen == key_len && strncmp(p, key, key_len) == 0) {
                size_t vlen = pair_len - klen - 1U;
                char raw_val[256];
                if (vlen >= sizeof(raw_val)) {
                    vlen = sizeof(raw_val) - 1U;
                }
                memcpy(raw_val, eq + 1, vlen);
                raw_val[vlen] = '\0';
                echobean_prov_url_decode(raw_val, out, out_size);
                return true;
            }
        }
        if (!amp) {
            break;
        }
        p = amp + 1;
    }
    return false;
}

static const char *skip_ws(const char *p)
{
    while (p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) {
        p++;
    }
    return p;
}

static const char *find_top_level_json_value(const char *json, const char *key)
{
    if (!json || !key || key[0] == '\0') {
        return NULL;
    }
    size_t key_len = strlen(key);
    int depth = 0;
    const char *p = json;
    while (*p != '\0') {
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
            const char *str_start = p;
            bool has_escape = false;
            while (*p != '\0' && *p != '"') {
                if (*p == '\\' && p[1] != '\0') {
                    has_escape = true;
                    p += 2;
                } else {
                    p++;
                }
            }
            size_t token_len = (size_t)(p - str_start);
            if (*p == '"') {
                p++;
            }
            if (depth == 1 && !has_escape && token_len == key_len &&
                strncmp(str_start, key, key_len) == 0) {
                const char *after = skip_ws(p);
                if (*after == ':') {
                    return skip_ws(after + 1);
                }
            }
        } else {
            p++;
        }
    }
    return NULL;
}

bool echobean_prov_parse_json_string(
    const char *json,
    const char *key,
    char *out,
    size_t out_size)
{
    if (out && out_size > 0) {
        out[0] = '\0';
    }
    if (!json || !key || key[0] == '\0' || !out || out_size == 0) {
        return false;
    }
    const char *val = find_top_level_json_value(json, key);
    if (!val || *val != '"') {
        return false;
    }
    val++; /* skip opening quote */
    size_t w = 0;
    while (*val != '\0' && *val != '"') {
        if (*val == '\\' && val[1] != '\0') {
            char esc = val[1];
            if (esc == 'u' &&
                isxdigit((unsigned char)val[2]) &&
                isxdigit((unsigned char)val[3]) &&
                isxdigit((unsigned char)val[4]) &&
                isxdigit((unsigned char)val[5])) {
                unsigned int cp = 0;
                for (int k = 0; k < 4; ++k) {
                    cp = (cp << 4) | (unsigned int)hex_val(val[2 + k]);
                }
                if (cp > 0 && cp < 0x80U) {
                    if (w + 1 < out_size) {
                        out[w++] = (char)cp;
                    }
                } else if (cp >= 0x80U && cp <= 0x7FFU) {
                    if (w + 2 < out_size) {
                        out[w++] = (char)(0xC0U | (cp >> 6));
                        out[w++] = (char)(0x80U | (cp & 0x3FU));
                    }
                } else if (cp >= 0x800U) {
                    if (w + 3 < out_size) {
                        out[w++] = (char)(0xE0U | (cp >> 12));
                        out[w++] = (char)(0x80U | ((cp >> 6) & 0x3FU));
                        out[w++] = (char)(0x80U | (cp & 0x3FU));
                    }
                }
                val += 6;
                continue;
            }
            char decoded = esc;
            if (esc == 'n') decoded = '\n';
            else if (esc == 'r') decoded = '\r';
            else if (esc == 't') decoded = '\t';
            else if (esc == 'b') decoded = '\b';
            else if (esc == 'f') decoded = '\f';
            else if (esc == '"' || esc == '\\' || esc == '/') decoded = esc;
            if (w + 1 < out_size) {
                out[w++] = decoded;
            }
            val += 2;
        } else {
            if (w + 1 < out_size) {
                out[w++] = *val;
            }
            val++;
        }
    }
    if (*val != '"') {
        out[0] = '\0';
        return false;
    }
    out[w] = '\0';
    return true;
}

bool echobean_prov_parse_json_uint16(
    const char *json,
    const char *key,
    uint16_t *out_val)
{
    if (!json || !key || key[0] == '\0' || !out_val) {
        return false;
    }
    const char *val = find_top_level_json_value(json, key);
    if (!val) {
        return false;
    }
    bool quoted = false;
    if (*val == '"') {
        quoted = true;
        val++;
    }
    if (!isdigit((unsigned char)*val)) {
        return false;
    }
    char *endptr = NULL;
    unsigned long parsed = strtoul(val, &endptr, 10);
    if (endptr == val || parsed > 65535UL) {
        return false;
    }
    if (quoted) {
        if (*endptr != '"') {
            return false;
        }
    } else {
        char after = *endptr;
        if (after != '\0' && after != ',' && after != '}' && after != ']' &&
            !isspace((unsigned char)after)) {
            return false;
        }
    }
    *out_val = (uint16_t)parsed;
    return true;
}

static void json_escape_into(const char *src, char *dst, size_t dst_size)
{
    if (!dst || dst_size == 0) {
        return;
    }
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t w = 0;
    for (size_t i = 0; src[i] != '\0' && w + 1 < dst_size; ++i) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            if (w + 2 >= dst_size) break;
            dst[w++] = '\\';
            dst[w++] = (char)c;
        } else if (c == '\n') {
            if (w + 2 >= dst_size) break;
            dst[w++] = '\\';
            dst[w++] = 'n';
        } else if (c == '\r') {
            if (w + 2 >= dst_size) break;
            dst[w++] = '\\';
            dst[w++] = 'r';
        } else if (c == '\t') {
            if (w + 2 >= dst_size) break;
            dst[w++] = '\\';
            dst[w++] = 't';
        } else if (c >= 0x20U) {
            dst[w++] = (char)c;
        }
    }
    dst[w] = '\0';
}

static void trim_ascii_ws(char *s)
{
    if (!s) {
        return;
    }
    size_t len = strlen(s);
    size_t start = 0;
    while (start < len && isspace((unsigned char)s[start])) {
        start++;
    }
    while (len > start && isspace((unsigned char)s[len - 1])) {
        len--;
    }
    if (start > 0 && len > start) {
        memmove(s, s + start, len - start);
    }
    s[len - start] = '\0';
}

static size_t base64_encode_into(
    const uint8_t *src,
    size_t src_len,
    char *dst,
    size_t dst_size)
{
    static const char k_b64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t encoded_len = ((src_len + 2U) / 3U) * 4U;
    if (!dst || dst_size <= encoded_len) {
        return 0U;
    }
    size_t out = 0U;
    for (size_t i = 0; i < src_len; i += 3U) {
        uint32_t a = src[i];
        uint32_t b = (i + 1U < src_len) ? src[i + 1U] : 0U;
        uint32_t c = (i + 2U < src_len) ? src[i + 2U] : 0U;
        uint32_t triple = (a << 16) | (b << 8) | c;
        dst[out++] = k_b64[(triple >> 18) & 0x3FU];
        dst[out++] = k_b64[(triple >> 12) & 0x3FU];
        dst[out++] = (i + 1U < src_len) ? k_b64[(triple >> 6) & 0x3FU] : '=';
        dst[out++] = (i + 2U < src_len) ? k_b64[triple & 0x3FU] : '=';
    }
    dst[out] = '\0';
    return out;
}

static bool parse_u32_arg(const char **cursor, uint32_t *out_val)
{
    if (!cursor || !*cursor || !out_val) {
        return false;
    }
    const char *p = *cursor;
    while (*p != '\0' && isspace((unsigned char)*p)) {
        p++;
    }
    if (!isdigit((unsigned char)*p)) {
        return false;
    }
    char *end = NULL;
    unsigned long v = strtoul(p, &end, 10);
    if (end == p || v > 0xFFFFFFFFUL) {
        return false;
    }
    *out_val = (uint32_t)v;
    *cursor = end;
    return true;
}

static int handle_offline_serial_cmd(const char *p, char *out_reply, size_t reply_size)
{
    if (strncmp(p, "ECHOBEAN_OFFLINE_PEEK", 21) == 0 &&
        (p[21] == '\0' || isspace((unsigned char)p[21]))) {
        if (echobean_offline_is_recording()) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_PEEK_ACK {\"ok\":false,\"error\":\"recording_active\"}");
            return 1;
        }
        echobean_offline_slot_info_t slot;
        int rc = echobean_offline_peek_oldest(&slot);
        if (rc == ECHOBEAN_OFFLINE_ERR_EMPTY) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_PEEK_ACK {\"ok\":true,\"empty\":true,\"pending\":0}");
            return 1;
        }
        if (rc != ECHOBEAN_OFFLINE_OK) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_PEEK_ACK {\"ok\":false,\"error\":\"unavailable\"}");
            return 1;
        }
        echobean_offline_touch_usb_sync();
        int n = snprintf(
            out_reply,
            reply_size,
            "ECHOBEAN_OFFLINE_PEEK_ACK {\"ok\":true,\"empty\":false,\"pending\":%u,"
            "\"slot\":%lu,\"seq\":%lu,\"sample_rate\":%lu,\"data_len\":%lu,"
            "\"crc32\":\"%08lx\",\"hl\":%s}",
            (unsigned)echobean_offline_pending_count(),
            (unsigned long)slot.slot_index,
            (unsigned long)slot.seq,
            (unsigned long)slot.sample_rate,
            (unsigned long)slot.data_len,
            (unsigned long)slot.crc32,
            slot.is_highlight ? "true" : "false");
        return (n > 0 && (size_t)n < reply_size) ? 1 : -1;
    }

    if (strncmp(p, "ECHOBEAN_OFFLINE_READ", 21) == 0 &&
        (p[21] == '\0' || isspace((unsigned char)p[21]))) {
        if (echobean_offline_is_recording()) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_READ_ACK {\"ok\":false,\"error\":\"recording_active\"}");
            return 1;
        }
        const char *cursor = p + 21;
        uint32_t req_seq = 0U, offset = 0U, req_len = 0U;
        if (!parse_u32_arg(&cursor, &req_seq) ||
            !parse_u32_arg(&cursor, &offset) ||
            !parse_u32_arg(&cursor, &req_len) ||
            req_seq == 0U || req_len == 0U || req_len > 768U) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_READ_ACK {\"ok\":false,\"error\":\"invalid_args\"}");
            return 1;
        }
        echobean_offline_slot_info_t slot;
        int prc = echobean_offline_peek_oldest(&slot);
        if (prc == ECHOBEAN_OFFLINE_ERR_EMPTY) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_READ_ACK {\"ok\":false,\"error\":\"empty\"}");
            return 1;
        }
        if (prc != ECHOBEAN_OFFLINE_OK || slot.seq != req_seq) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_READ_ACK {\"ok\":false,\"error\":\"seq_mismatch\"}");
            return 1;
        }
        uint8_t raw[768];
        int got = echobean_offline_read_chunk(slot.slot_index, (size_t)offset, raw, (size_t)req_len);
        if (got < 0) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_READ_ACK {\"ok\":false,\"error\":\"io\"}");
            return 1;
        }
        char b64[1028];
        if (got > 0 && base64_encode_into(raw, (size_t)got, b64, sizeof(b64)) == 0U) {
            return -1;
        }
        if (got == 0) {
            b64[0] = '\0';
        }
        echobean_offline_touch_usb_sync();
        int n = snprintf(
            out_reply,
            reply_size,
            "ECHOBEAN_OFFLINE_READ_ACK {\"ok\":true,\"seq\":%lu,\"offset\":%lu,\"len\":%d,\"data\":\"%s\"}",
            (unsigned long)slot.seq,
            (unsigned long)offset,
            got,
            b64);
        return (n > 0 && (size_t)n < reply_size) ? 1 : -1;
    }

    if (strncmp(p, "ECHOBEAN_OFFLINE_POP", 20) == 0 &&
        (p[20] == '\0' || isspace((unsigned char)p[20]))) {
        if (echobean_offline_is_recording()) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_POP_ACK {\"ok\":false,\"error\":\"recording_active\"}");
            return 1;
        }
        const char *cursor = p + 20;
        uint32_t req_seq = 0U;
        if (!parse_u32_arg(&cursor, &req_seq) || req_seq == 0U) {
            snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_POP_ACK {\"ok\":false,\"error\":\"invalid_args\"}");
            return 1;
        }
        int rc = echobean_offline_pop_if_seq(req_seq);
        if (rc == ECHOBEAN_OFFLINE_OK) {
            echobean_offline_touch_usb_sync();
            snprintf(
                out_reply,
                reply_size,
                "ECHOBEAN_OFFLINE_POP_ACK {\"ok\":true,\"popped_seq\":%lu,\"pending\":%u}",
                (unsigned long)req_seq,
                (unsigned)echobean_offline_pending_count());
            return 1;
        }
        const char *err = (rc == ECHOBEAN_OFFLINE_ERR_EMPTY) ? "empty" : "seq_mismatch";
        snprintf(out_reply, reply_size, "ECHOBEAN_OFFLINE_POP_ACK {\"ok\":false,\"error\":\"%s\"}", err);
        return 1;
    }

    return 0;
}

int echobean_prov_handle_serial_line(
    const char *line,
    const char *device_id,
    const char *firmware_version,
    echobean_prov_config_t *io_cfg,
    bool *out_should_save_reboot,
    char *out_reply,
    size_t reply_size)
{
    if (out_should_save_reboot) {
        *out_should_save_reboot = false;
    }
    if (out_reply && reply_size > 0) {
        out_reply[0] = '\0';
    }
    if (!line || !out_reply || reply_size == 0) {
        return -1;
    }

    const char *p = skip_ws(line);
    if (strncmp(p, "ECHOBEAN_INFO", 13) == 0 &&
        (p[13] == '\0' || isspace((unsigned char)p[13]))) {
        char esc_id[96];
        char esc_fw[64];
        const char *eff_id = NULL;
        if (io_cfg && !echobean_prov_device_id_is_placeholder(io_cfg->device_id)) {
            eff_id = io_cfg->device_id;
        } else if (device_id && device_id[0] != '\0') {
            eff_id = device_id;
        } else {
            eff_id = "folotoy-passport-01";
        }
        json_escape_into(eff_id, esc_id, sizeof(esc_id));
        json_escape_into(
            (firmware_version && firmware_version[0] != '\0') ? firmware_version : "1.6.1",
            esc_fw,
            sizeof(esc_fw));
        bool has_wifi = (io_cfg != NULL) && echobean_prov_has_wifi_creds(io_cfg);
        size_t offline_pending = echobean_offline_pending_count();
        int n = snprintf(
            out_reply,
            reply_size,
            "ECHOBEAN_INFO_ACK {\"ok\":true,\"board\":\"%s\",\"device_id\":\"%s\","
            "\"firmware\":\"%s\",\"mdns\":true,\"has_wifi\":%s,\"offline_pending\":%u}",
            ECHOBEAN_PROV_BOARD_NAME,
            esc_id,
            esc_fw,
            has_wifi ? "true" : "false",
            (unsigned)offline_pending);
        return (n > 0 && (size_t)n < reply_size) ? 1 : -1;
    }

    int off_rc = handle_offline_serial_cmd(p, out_reply, reply_size);
    if (off_rc != 0) {
        return off_rc;
    }

    if (strncmp(p, "ECHOBEAN_PROV", 13) == 0 &&
        (p[13] == '\0' || isspace((unsigned char)p[13]))) {
        if (!io_cfg) {
            return -1;
        }
        const char *json = skip_ws(p + 13);
        if (*json != '{') {
            snprintf(out_reply, reply_size, "ECHOBEAN_PROV_ACK {\"ok\":false,\"error\":\"invalid_json\"}");
            return 1;
        }

        echobean_prov_config_t next_cfg;
        memset(&next_cfg, 0, sizeof(next_cfg));

        (void)echobean_prov_parse_json_string(json, "ssid", next_cfg.wifi_ssid, sizeof(next_cfg.wifi_ssid));
        (void)echobean_prov_parse_json_string(json, "pass", next_cfg.wifi_pass, sizeof(next_cfg.wifi_pass));
        (void)echobean_prov_parse_json_string(json, "ssid1", next_cfg.wifi_backup_ssid[0], sizeof(next_cfg.wifi_backup_ssid[0]));
        (void)echobean_prov_parse_json_string(json, "pass1", next_cfg.wifi_backup_pass[0], sizeof(next_cfg.wifi_backup_pass[0]));
        (void)echobean_prov_parse_json_string(json, "ssid2", next_cfg.wifi_backup_ssid[1], sizeof(next_cfg.wifi_backup_ssid[1]));
        (void)echobean_prov_parse_json_string(json, "pass2", next_cfg.wifi_backup_pass[1], sizeof(next_cfg.wifi_backup_pass[1]));
        if (!echobean_prov_parse_json_string(json, "host", next_cfg.server_host, sizeof(next_cfg.server_host))) {
            next_cfg.server_host[0] = '\0';
        }
        trim_ascii_ws(next_cfg.server_host);
        if (next_cfg.server_host[0] == '\0') {
            snprintf(next_cfg.server_host, sizeof(next_cfg.server_host), "auto");
        }

        uint16_t port = 0;
        if (echobean_prov_parse_json_uint16(json, "port", &port) && port > 0) {
            next_cfg.server_port = port;
        } else {
            next_cfg.server_port = ECHOBEAN_PROV_DEFAULT_PORT;
        }

        (void)echobean_prov_parse_json_string(json, "token", next_cfg.pairing_token, sizeof(next_cfg.pairing_token));
        if (!echobean_prov_parse_json_string(json, "name", next_cfg.device_name, sizeof(next_cfg.device_name))) {
            next_cfg.device_name[0] = '\0';
        }
        trim_ascii_ws(next_cfg.device_name);
        if (next_cfg.device_name[0] == '\0') {
            if (io_cfg->device_name[0] != '\0') {
                snprintf(next_cfg.device_name, sizeof(next_cfg.device_name), "%s", io_cfg->device_name);
            } else {
                snprintf(next_cfg.device_name, sizeof(next_cfg.device_name), "FoloToy AI Passport");
            }
        }

        bool has_device_id_field = echobean_prov_parse_json_string(
            json,
            "device_id",
            next_cfg.device_id,
            sizeof(next_cfg.device_id));
        trim_ascii_ws(next_cfg.device_id);
        if (echobean_prov_device_id_is_placeholder(next_cfg.device_id)) {
            if (has_device_id_field) {
#ifdef ESP_PLATFORM
                echobean_prov_default_device_id(next_cfg.device_id, sizeof(next_cfg.device_id));
#else
                next_cfg.device_id[0] = '\0';
#endif
            } else if (!echobean_prov_device_id_is_placeholder(io_cfg->device_id)) {
                snprintf(next_cfg.device_id, sizeof(next_cfg.device_id), "%s", io_cfg->device_id);
            } else {
#ifdef ESP_PLATFORM
                echobean_prov_default_device_id(next_cfg.device_id, sizeof(next_cfg.device_id));
#else
                next_cfg.device_id[0] = '\0';
#endif
            }
        }

        if (!echobean_prov_has_wifi_creds(&next_cfg)) {
            snprintf(out_reply, reply_size, "ECHOBEAN_PROV_ACK {\"ok\":false,\"error\":\"missing_ssid\"}");
            return 1;
        }

        *io_cfg = next_cfg;
        if (out_should_save_reboot) {
            *out_should_save_reboot = true;
        }

        char esc_host[192];
        json_escape_into(next_cfg.server_host, esc_host, sizeof(esc_host));
        int n = snprintf(
            out_reply,
            reply_size,
            "ECHOBEAN_PROV_ACK {\"ok\":true,\"saved\":true,\"rebooting\":true,\"host\":\"%s\"}",
            esc_host);
        return (n > 0 && (size_t)n < reply_size) ? 1 : -1;
    }

    return 0;
}

void echobean_prov_html_escape(const char *src, char *dst, size_t dst_size)
{
    if (!dst || dst_size == 0) {
        return;
    }
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t w = 0;
    for (size_t i = 0; src[i] != '\0' && w + 1 < dst_size; ++i) {
        const char *rep = NULL;
        if (src[i] == '&') rep = "&amp;";
        else if (src[i] == '<') rep = "&lt;";
        else if (src[i] == '>') rep = "&gt;";
        else if (src[i] == '"') rep = "&quot;";
        else if (src[i] == '\'') rep = "&#39;";
        if (rep) {
            size_t rlen = strlen(rep);
            if (w + rlen >= dst_size) break;
            memcpy(dst + w, rep, rlen);
            w += rlen;
        } else {
            dst[w++] = src[i];
        }
    }
    dst[w] = '\0';
}

/* ============================================================================
 * ESP-IDF NVS + SoftAP Captive Portal + mDNS Discovery
 * ============================================================================ */

#ifdef ESP_PLATFORM

#ifndef CONFIG_ECHOBEAN_WIFI_SSID
#define CONFIG_ECHOBEAN_WIFI_SSID ""
#endif
#ifndef CONFIG_ECHOBEAN_WIFI_PASS
#define CONFIG_ECHOBEAN_WIFI_PASS ""
#endif
#ifndef CONFIG_ECHOBEAN_SERVER_HOST
#define CONFIG_ECHOBEAN_SERVER_HOST "auto"
#endif
#ifndef CONFIG_ECHOBEAN_SERVER_PORT
#define CONFIG_ECHOBEAN_SERVER_PORT 8765
#endif
#ifndef CONFIG_ECHOBEAN_DEVICE_NAME
#define CONFIG_ECHOBEAN_DEVICE_NAME "FoloToy AI Passport"
#endif
#ifndef CONFIG_ECHOBEAN_DEVICE_ID
#define CONFIG_ECHOBEAN_DEVICE_ID ""
#endif
#ifndef CONFIG_ECHOBEAN_DEVICE_TOKEN
#define CONFIG_ECHOBEAN_DEVICE_TOKEN ""
#endif

static const char *TAG = "echobean_prov";

static bool s_mdns_initialized = false;
static httpd_handle_t s_httpd = NULL;
static volatile bool s_dns_running = false;
static TaskHandle_t s_dns_task = NULL;
static echobean_prov_config_t s_portal_cfg;
static TaskHandle_t s_serial_task = NULL;
static char s_serial_device_id[48] = "";
static char s_serial_fw_ver[32] = "1.6.1";
static echobean_prov_config_t s_serial_cfg;
static echobean_serial_event_cb_t s_serial_evt_cb = NULL;
static void *s_serial_evt_ctx = NULL;

void echobean_prov_default_device_id(char *out, size_t out_size)
{
    if (!out || out_size == 0) {
        return;
    }
    uint8_t mac[6] = {0};
    if (esp_read_mac(mac, ESP_MAC_WIFI_STA) == ESP_OK) {
        echobean_prov_format_mac_device_id(mac, out, out_size);
    } else {
        snprintf(out, out_size, "folotoy-passport-01");
    }
}

void echobean_prov_set_serial_event_cb(echobean_serial_event_cb_t cb, void *user_ctx)
{
    s_serial_evt_cb = cb;
    s_serial_evt_ctx = user_ctx;
}

static void apply_kconfig_defaults(echobean_prov_config_t *cfg)
{
    memset(cfg, 0, sizeof(*cfg));
    if (strcmp(CONFIG_ECHOBEAN_WIFI_SSID, "YourWiFiSSID") != 0) {
        snprintf(cfg->wifi_ssid, sizeof(cfg->wifi_ssid), "%s", CONFIG_ECHOBEAN_WIFI_SSID);
    }
    if (strcmp(CONFIG_ECHOBEAN_WIFI_PASS, "YourWiFiPassword") != 0) {
        snprintf(cfg->wifi_pass, sizeof(cfg->wifi_pass), "%s", CONFIG_ECHOBEAN_WIFI_PASS);
    }
    snprintf(cfg->server_host, sizeof(cfg->server_host), "%s",
             CONFIG_ECHOBEAN_SERVER_HOST[0] ? CONFIG_ECHOBEAN_SERVER_HOST : "auto");
    cfg->server_port = (uint16_t)CONFIG_ECHOBEAN_SERVER_PORT;
    if (cfg->server_port == 0) {
        cfg->server_port = ECHOBEAN_PROV_DEFAULT_PORT;
    }
    snprintf(cfg->pairing_token, sizeof(cfg->pairing_token), "%s", CONFIG_ECHOBEAN_DEVICE_TOKEN);
    snprintf(cfg->device_name, sizeof(cfg->device_name), "%s",
             CONFIG_ECHOBEAN_DEVICE_NAME[0] ? CONFIG_ECHOBEAN_DEVICE_NAME : "FoloToy AI Passport");
    if (!echobean_prov_device_id_is_placeholder(CONFIG_ECHOBEAN_DEVICE_ID)) {
        snprintf(cfg->device_id, sizeof(cfg->device_id), "%s", CONFIG_ECHOBEAN_DEVICE_ID);
        trim_ascii_ws(cfg->device_id);
    } else {
        echobean_prov_default_device_id(cfg->device_id, sizeof(cfg->device_id));
    }
}

static void read_nvs_str_or_keep(nvs_handle_t h, const char *key, char *dst, size_t dst_size)
{
    size_t len = dst_size;
    char tmp[128];
    if (dst_size > sizeof(tmp)) {
        len = sizeof(tmp);
    }
    esp_err_t err = nvs_get_str(h, key, tmp, &len);
    if (err == ESP_OK) {
        snprintf(dst, dst_size, "%s", tmp);
    }
}

int echobean_prov_load_config(echobean_prov_config_t *out_cfg)
{
    if (!out_cfg) {
        return -1;
    }
    apply_kconfig_defaults(out_cfg);

    nvs_handle_t h;
    esp_err_t err = nvs_open(ECHOBEAN_PROV_NVS_NAMESPACE, NVS_READONLY, &h);
    if (err == ESP_ERR_NVS_NOT_FOUND) {
        return 0;
    }
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "nvs_open readonly failed: %s", esp_err_to_name(err));
        return -1;
    }

    read_nvs_str_or_keep(h, "wifi_ssid", out_cfg->wifi_ssid, sizeof(out_cfg->wifi_ssid));
    read_nvs_str_or_keep(h, "wifi_pass", out_cfg->wifi_pass, sizeof(out_cfg->wifi_pass));
    read_nvs_str_or_keep(h, "ssid1", out_cfg->wifi_backup_ssid[0], sizeof(out_cfg->wifi_backup_ssid[0]));
    read_nvs_str_or_keep(h, "pass1", out_cfg->wifi_backup_pass[0], sizeof(out_cfg->wifi_backup_pass[0]));
    read_nvs_str_or_keep(h, "ssid2", out_cfg->wifi_backup_ssid[1], sizeof(out_cfg->wifi_backup_ssid[1]));
    read_nvs_str_or_keep(h, "pass2", out_cfg->wifi_backup_pass[1], sizeof(out_cfg->wifi_backup_pass[1]));
    read_nvs_str_or_keep(h, "server_host", out_cfg->server_host, sizeof(out_cfg->server_host));
    read_nvs_str_or_keep(h, "pairing_token", out_cfg->pairing_token, sizeof(out_cfg->pairing_token));
    read_nvs_str_or_keep(h, "device_name", out_cfg->device_name, sizeof(out_cfg->device_name));

    char nvs_dev_id[48] = {0};
    read_nvs_str_or_keep(h, "device_id", nvs_dev_id, sizeof(nvs_dev_id));
    trim_ascii_ws(nvs_dev_id);
    if (!echobean_prov_device_id_is_placeholder(nvs_dev_id)) {
        snprintf(out_cfg->device_id, sizeof(out_cfg->device_id), "%s", nvs_dev_id);
    }

    uint16_t port = 0;
    if (nvs_get_u16(h, "server_port", &port) == ESP_OK && port > 0) {
        out_cfg->server_port = port;
    }
    nvs_close(h);

    if (out_cfg->server_host[0] == '\0') {
        snprintf(out_cfg->server_host, sizeof(out_cfg->server_host), "auto");
    }
    if (out_cfg->device_name[0] == '\0') {
        snprintf(out_cfg->device_name, sizeof(out_cfg->device_name), "FoloToy AI Passport");
    }
    if (echobean_prov_device_id_is_placeholder(out_cfg->device_id)) {
        echobean_prov_default_device_id(out_cfg->device_id, sizeof(out_cfg->device_id));
    }
    return 0;
}

int echobean_prov_save_config(const echobean_prov_config_t *cfg)
{
    if (!cfg) {
        return -1;
    }
    nvs_handle_t h;
    esp_err_t err = nvs_open(ECHOBEAN_PROV_NVS_NAMESPACE, NVS_READWRITE, &h);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs_open readwrite failed: %s", esp_err_to_name(err));
        return -1;
    }

    const char *host = (cfg->server_host[0] != '\0') ? cfg->server_host : "auto";
    const char *name = (cfg->device_name[0] != '\0') ? cfg->device_name : "FoloToy AI Passport";
    uint16_t port = (cfg->server_port > 0) ? cfg->server_port : ECHOBEAN_PROV_DEFAULT_PORT;

    char resolved_dev_id[48] = {0};
    if (!echobean_prov_device_id_is_placeholder(cfg->device_id)) {
        snprintf(resolved_dev_id, sizeof(resolved_dev_id), "%s", cfg->device_id);
        trim_ascii_ws(resolved_dev_id);
    } else {
        echobean_prov_default_device_id(resolved_dev_id, sizeof(resolved_dev_id));
    }

    err = nvs_set_str(h, "wifi_ssid", cfg->wifi_ssid);
    if (err == ESP_OK) err = nvs_set_str(h, "wifi_pass", cfg->wifi_pass);
    if (err == ESP_OK) err = nvs_set_str(h, "ssid1", cfg->wifi_backup_ssid[0]);
    if (err == ESP_OK) err = nvs_set_str(h, "pass1", cfg->wifi_backup_pass[0]);
    if (err == ESP_OK) err = nvs_set_str(h, "ssid2", cfg->wifi_backup_ssid[1]);
    if (err == ESP_OK) err = nvs_set_str(h, "pass2", cfg->wifi_backup_pass[1]);
    if (err == ESP_OK) err = nvs_set_str(h, "server_host", host);
    if (err == ESP_OK) err = nvs_set_u16(h, "server_port", port);
    if (err == ESP_OK) err = nvs_set_str(h, "pairing_token", cfg->pairing_token);
    if (err == ESP_OK) err = nvs_set_str(h, "device_name", name);
    if (err == ESP_OK) err = nvs_set_str(h, "device_id", resolved_dev_id);
    if (err == ESP_OK) err = nvs_commit(h);

    nvs_close(h);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs_commit failed: %s", esp_err_to_name(err));
        return -1;
    }

    s_serial_cfg = *cfg;
    snprintf(s_serial_cfg.device_id, sizeof(s_serial_cfg.device_id), "%s", resolved_dev_id);
    snprintf(s_serial_device_id, sizeof(s_serial_device_id), "%s", resolved_dev_id);
    return 0;
}

static void html_escape(const char *src, char *dst, size_t dst_size)
{
    echobean_prov_html_escape(src, dst, dst_size);
}

static esp_err_t portal_root_get_handler(httpd_req_t *req)
{
    char esc_ssid[96];
    char esc_ssid1[96];
    char esc_ssid2[96];
    char esc_host[144];
    char esc_name[96];
    char esc_dev_id[96];
    html_escape(s_portal_cfg.wifi_ssid, esc_ssid, sizeof(esc_ssid));
    html_escape(s_portal_cfg.wifi_backup_ssid[0], esc_ssid1, sizeof(esc_ssid1));
    html_escape(s_portal_cfg.wifi_backup_ssid[1], esc_ssid2, sizeof(esc_ssid2));
    html_escape(echobean_prov_host_is_auto(&s_portal_cfg) ? "" : s_portal_cfg.server_host, esc_host, sizeof(esc_host));
    html_escape(s_portal_cfg.device_name, esc_name, sizeof(esc_name));
    html_escape(s_portal_cfg.device_id, esc_dev_id, sizeof(esc_dev_id));

    uint16_t port = s_portal_cfg.server_port ? s_portal_cfg.server_port : ECHOBEAN_PROV_DEFAULT_PORT;

    static char page[4096];
    int len = snprintf(
        page,
        sizeof(page),
        "<!doctype html><html><head><meta charset='utf-8'>"
        "<meta name='viewport' content='width=device-width,initial-scale=1'>"
        "<title>Echooooo Passport Setup</title>"
        "<style>"
        "body{margin:0;padding:18px;font-family:-apple-system,system-ui,sans-serif;background:#060a14;color:#f8fafc;}"
        ".card{max-width:420px;margin:0 auto;background:#0f172a;border:1px solid #1e293b;border-radius:16px;padding:18px;}"
        "h1{margin:0 0 6px;font-size:20px;color:#f8fafc;}p{margin:0 0 14px;font-size:13px;color:#94a3b8;}"
        "label{display:block;font-size:12px;color:#cbd5e1;margin:10px 0 4px;}"
        "input{width:100%%;box-sizing:border-box;padding:9px 11px;border-radius:10px;border:1px solid #334155;"
        "background:#020617;color:#f8fafc;font-size:14px;}"
        ".hint{font-size:11px;color:#64748b;margin-top:4px;}"
        "button{width:100%%;margin-top:16px;padding:12px;border:0;border-radius:10px;background:#6366f1;"
        "color:#fff;font-size:15px;font-weight:600;cursor:pointer;}"
        "</style></head><body><div class='card'>"
        "<h1>Echooooo Passport Setup</h1>"
        "<p>Configure up to 3 Wi-Fi networks (Home/Office/Hotspot) and Mac endpoint.</p>"
        "<form method='POST' action='/save'>"
        "<label>Primary 2.4GHz Wi-Fi SSID *</label>"
        "<input name='ssid' required maxlength='32' value='%s' placeholder='HomeWiFi'>"
        "<label>Primary Wi-Fi Password</label>"
        "<input name='pass' type='password' maxlength='64' placeholder='Leave blank to keep existing or open Wi-Fi'>"
        "<label>Backup Wi-Fi 1 SSID (optional)</label>"
        "<input name='ssid1' maxlength='32' value='%s' placeholder='OfficeWiFi'>"
        "<label>Backup Wi-Fi 1 Password</label>"
        "<input name='pass1' type='password' maxlength='64' placeholder='Leave blank to keep existing'>"
        "<label>Backup Wi-Fi 2 SSID (optional)</label>"
        "<input name='ssid2' maxlength='32' value='%s' placeholder='iPhone Hotspot'>"
        "<label>Backup Wi-Fi 2 Password</label>"
        "<input name='pass2' type='password' maxlength='64' placeholder='Leave blank to keep existing'>"
        "<label>Mac LAN IP / Remote Tunnel URL (optional)</label>"
        "<input name='host' maxlength='95' value='%s' placeholder='auto or https://mac.example.com'>"
        "<div class='hint'>Leave blank for LAN mDNS (_echobean._tcp), or enter IP / Tailscale / https:// tunnel.</div>"
        "<label>Echooooo Port</label>"
        "<input name='port' type='number' min='1' max='65535' value='%u'>"
        "<label>Pairing Token (optional)</label>"
        "<input name='token' maxlength='63' placeholder='Matches Mac settings if enabled'>"
        "<label>Device ID (optional)</label>"
        "<input name='device_id' maxlength='47' value='%s' placeholder='passport-xxxxxx'>"
        "<label>Device Name</label>"
        "<input name='name' maxlength='63' value='%s'>"
        "<button type='submit'>Save &amp; Connect</button>"
        "</form></div></body></html>",
        esc_ssid,
        esc_ssid1,
        esc_ssid2,
        esc_host,
        (unsigned)port,
        esc_dev_id,
        esc_name);

    if (len < 0 || (size_t)len >= sizeof(page)) {
        httpd_resp_send_500(req);
        return ESP_FAIL;
    }
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    return httpd_resp_send(req, page, len);
}

static void reboot_timer_task(void *arg)
{
    (void)arg;
    vTaskDelay(pdMS_TO_TICKS(1200));
    esp_restart();
}

static esp_err_t portal_save_post_handler(httpd_req_t *req)
{
    static char body[1280];
    int total = req->content_len;
    if (total <= 0 || total >= (int)sizeof(body)) {
        httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "Invalid form size");
        return ESP_FAIL;
    }
    int received = 0;
    while (received < total) {
        int r = httpd_req_recv(req, body + received, total - received);
        if (r <= 0) {
            if (r == HTTPD_SOCK_ERR_TIMEOUT) {
                continue;
            }
            httpd_resp_send_500(req);
            return ESP_FAIL;
        }
        received += r;
    }
    body[received] = '\0';

    echobean_prov_config_t next_cfg;
    memset(&next_cfg, 0, sizeof(next_cfg));

    echobean_prov_parse_form_field(body, "ssid", next_cfg.wifi_ssid, sizeof(next_cfg.wifi_ssid));
    echobean_prov_parse_form_field(body, "pass", next_cfg.wifi_pass, sizeof(next_cfg.wifi_pass));
    echobean_prov_parse_form_field(body, "ssid1", next_cfg.wifi_backup_ssid[0], sizeof(next_cfg.wifi_backup_ssid[0]));
    echobean_prov_parse_form_field(body, "pass1", next_cfg.wifi_backup_pass[0], sizeof(next_cfg.wifi_backup_pass[0]));
    echobean_prov_parse_form_field(body, "ssid2", next_cfg.wifi_backup_ssid[1], sizeof(next_cfg.wifi_backup_ssid[1]));
    echobean_prov_parse_form_field(body, "pass2", next_cfg.wifi_backup_pass[1], sizeof(next_cfg.wifi_backup_pass[1]));
    echobean_prov_parse_form_field(body, "host", next_cfg.server_host, sizeof(next_cfg.server_host));
    echobean_prov_parse_form_field(body, "token", next_cfg.pairing_token, sizeof(next_cfg.pairing_token));
    echobean_prov_parse_form_field(body, "device_id", next_cfg.device_id, sizeof(next_cfg.device_id));
    echobean_prov_parse_form_field(body, "name", next_cfg.device_name, sizeof(next_cfg.device_name));

    /* Preserve saved passwords/token when submitted blank for the same SSID */
    if (next_cfg.wifi_pass[0] == '\0' &&
        s_portal_cfg.wifi_pass[0] != '\0' &&
        strcmp(next_cfg.wifi_ssid, s_portal_cfg.wifi_ssid) == 0) {
        snprintf(next_cfg.wifi_pass, sizeof(next_cfg.wifi_pass), "%s", s_portal_cfg.wifi_pass);
    }
    for (int i = 0; i < ECHOBEAN_PROV_BACKUP_WIFI_COUNT; ++i) {
        if (next_cfg.wifi_backup_pass[i][0] == '\0' &&
            s_portal_cfg.wifi_backup_pass[i][0] != '\0' &&
            next_cfg.wifi_backup_ssid[i][0] != '\0' &&
            strcmp(next_cfg.wifi_backup_ssid[i], s_portal_cfg.wifi_backup_ssid[i]) == 0) {
            snprintf(
                next_cfg.wifi_backup_pass[i],
                sizeof(next_cfg.wifi_backup_pass[i]),
                "%s",
                s_portal_cfg.wifi_backup_pass[i]);
        }
    }
    if (next_cfg.pairing_token[0] == '\0' && s_portal_cfg.pairing_token[0] != '\0') {
        snprintf(next_cfg.pairing_token, sizeof(next_cfg.pairing_token), "%s", s_portal_cfg.pairing_token);
    }

    char port_buf[16] = {0};
    echobean_prov_parse_form_field(body, "port", port_buf, sizeof(port_buf));
    long p = strtol(port_buf, NULL, 10);
    next_cfg.server_port = (p > 0 && p <= 65535) ? (uint16_t)p : ECHOBEAN_PROV_DEFAULT_PORT;

    if (!echobean_prov_has_wifi_creds(&next_cfg)) {
        httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "Wi-Fi SSID is required");
        return ESP_FAIL;
    }
    if (next_cfg.server_host[0] == '\0') {
        snprintf(next_cfg.server_host, sizeof(next_cfg.server_host), "auto");
    }
    if (next_cfg.device_name[0] == '\0') {
        snprintf(next_cfg.device_name, sizeof(next_cfg.device_name), "FoloToy AI Passport");
    }
    trim_ascii_ws(next_cfg.device_id);
    if (echobean_prov_device_id_is_placeholder(next_cfg.device_id)) {
        echobean_prov_default_device_id(next_cfg.device_id, sizeof(next_cfg.device_id));
    }

    if (echobean_prov_save_config(&next_cfg) != 0) {
        httpd_resp_send_500(req);
        return ESP_FAIL;
    }

    static const char k_saved_html[] =
        "<!doctype html><html><head><meta charset='utf-8'>"
        "<meta name='viewport' content='width=device-width,initial-scale=1'>"
        "<title>Saved</title><style>"
        "body{margin:0;padding:24px;font-family:-apple-system,system-ui,sans-serif;background:#060a14;color:#f8fafc;}"
        ".card{max-width:420px;margin:0 auto;background:#0f172a;border:1px solid #1e293b;border-radius:16px;padding:20px;}"
        "</style></head><body><div class='card'>"
        "<h2>Configuration Saved</h2>"
        "<p>Passport is rebooting to join your Wi-Fi and discover Echooooo Mac.</p>"
        "</div></body></html>";

    httpd_resp_set_type(req, "text/html; charset=utf-8");
    httpd_resp_send(req, k_saved_html, HTTPD_RESP_USE_STRLEN);

    xTaskCreate(reboot_timer_task, "eb_reboot", 2048, NULL, 3, NULL);
    return ESP_OK;
}

static esp_err_t captive_redirect_handler(httpd_req_t *req)
{
    httpd_resp_set_status(req, "302 Found");
    httpd_resp_set_hdr(req, "Location", "http://192.168.4.1/");
    httpd_resp_send(req, NULL, 0);
    return ESP_OK;
}

static esp_err_t http_404_redirect_handler(httpd_req_t *req, httpd_err_code_t err)
{
    (void)err;
    return captive_redirect_handler(req);
}

/* Minimal captive-portal DNS server replying 192.168.4.1 for all A queries */
static void captive_dns_task_fn(void *arg)
{
    (void)arg;
    int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (sock < 0) {
        s_dns_task = NULL;
        vTaskDelete(NULL);
        return;
    }

    struct sockaddr_in addr = {
        .sin_family = AF_INET,
        .sin_port = htons(53),
        .sin_addr.s_addr = htonl(INADDR_ANY),
    };
    if (bind(sock, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(sock);
        s_dns_task = NULL;
        vTaskDelete(NULL);
        return;
    }

    struct timeval tv = {.tv_sec = 1, .tv_usec = 0};
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    uint8_t buf[256];
    uint32_t ap_ip = inet_addr(ECHOBEAN_PROV_AP_IP);

    while (s_dns_running) {
        struct sockaddr_in client_addr;
        socklen_t client_len = sizeof(client_addr);
        int len = recvfrom(sock, buf, sizeof(buf) - 16, 0, (struct sockaddr *)&client_addr, &client_len);
        if (len < 12) {
            continue;
        }
        /* Set response flags: QR=1, AA=1, RCODE=0; QDCOUNT=1, ANCOUNT=1 */
        buf[2] = 0x84;
        buf[3] = 0x00;
        buf[6] = 0x00;
        buf[7] = 0x01;
        buf[8] = 0x00;
        buf[9] = 0x00;
        buf[10] = 0x00;
        buf[11] = 0x00;

        /* Append compressed pointer answer (NAME=0xC00C, TYPE=A, CLASS=IN, TTL=60, RDLEN=4) */
        if ((size_t)len + 16U <= sizeof(buf)) {
            uint8_t *ans = buf + len;
            ans[0] = 0xC0;
            ans[1] = 0x0C;
            ans[2] = 0x00;
            ans[3] = 0x01;
            ans[4] = 0x00;
            ans[5] = 0x01;
            ans[6] = 0x00;
            ans[7] = 0x00;
            ans[8] = 0x00;
            ans[9] = 60;
            ans[10] = 0x00;
            ans[11] = 0x04;
            memcpy(ans + 12, &ap_ip, 4);
            sendto(sock, buf, len + 16, 0, (struct sockaddr *)&client_addr, client_len);
        }
    }

    close(sock);
    s_dns_task = NULL;
    vTaskDelete(NULL);
}

int echobean_prov_start_softap_portal(const echobean_prov_config_t *current_cfg)
{
    if (current_cfg) {
        s_portal_cfg = *current_cfg;
    } else {
        apply_kconfig_defaults(&s_portal_cfg);
    }

    esp_err_t net_err = esp_netif_init();
    if (net_err != ESP_OK && net_err != ESP_ERR_INVALID_STATE) {
        ESP_ERROR_CHECK(net_err);
    }
    esp_err_t loop_err = esp_event_loop_create_default();
    if (loop_err != ESP_OK && loop_err != ESP_ERR_INVALID_STATE) {
        ESP_ERROR_CHECK(loop_err);
    }

    if (esp_netif_get_handle_from_ifkey("WIFI_AP_DEF") == NULL) {
        esp_netif_create_default_wifi_ap();
    }

    /* Initialize Wi-Fi if not started yet; otherwise stop STA cleanly before switching to AP */
    wifi_mode_t cur_mode = WIFI_MODE_NULL;
    if (esp_wifi_get_mode(&cur_mode) == ESP_ERR_WIFI_NOT_INIT) {
        wifi_init_config_t init_cfg = WIFI_INIT_CONFIG_DEFAULT();
        ESP_ERROR_CHECK(esp_wifi_init(&init_cfg));
    } else {
        (void)esp_wifi_disconnect();
        (void)esp_wifi_stop();
    }

    wifi_config_t ap_cfg = {0};
    snprintf((char *)ap_cfg.ap.ssid, sizeof(ap_cfg.ap.ssid), "%s", ECHOBEAN_PROV_AP_SSID);
    ap_cfg.ap.ssid_len = (uint8_t)strlen(ECHOBEAN_PROV_AP_SSID);
    ap_cfg.ap.channel = 1;
    ap_cfg.ap.max_connection = 4;
    ap_cfg.ap.authmode = WIFI_AUTH_OPEN;

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_AP));
    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_AP, &ap_cfg));
    ESP_ERROR_CHECK(esp_wifi_start());

    if (!s_dns_running) {
        s_dns_running = true;
        xTaskCreate(captive_dns_task_fn, "eb_dns", 2560, NULL, 3, &s_dns_task);
    }

    if (!s_httpd) {
        httpd_config_t httpd_cfg = HTTPD_DEFAULT_CONFIG();
        httpd_cfg.stack_size = 4608;
        httpd_cfg.max_uri_handlers = 8;
        httpd_cfg.lru_purge_enable = true;

        if (httpd_start(&s_httpd, &httpd_cfg) != ESP_OK) {
            ESP_LOGE(TAG, "Failed to start provisioning HTTP server");
            return -1;
        }

        static const httpd_uri_t u_root = {.uri = "/", .method = HTTP_GET, .handler = portal_root_get_handler};
        static const httpd_uri_t u_save = {.uri = "/save", .method = HTTP_POST, .handler = portal_save_post_handler};
        static const httpd_uri_t u_204 = {.uri = "/generate_204", .method = HTTP_GET, .handler = captive_redirect_handler};
        static const httpd_uri_t u_ios = {.uri = "/hotspot-detect.html", .method = HTTP_GET, .handler = captive_redirect_handler};
        static const httpd_uri_t u_win = {.uri = "/connecttest.txt", .method = HTTP_GET, .handler = captive_redirect_handler};
        static const httpd_uri_t u_ncsi = {.uri = "/ncsi.txt", .method = HTTP_GET, .handler = captive_redirect_handler};

        httpd_register_uri_handler(s_httpd, &u_root);
        httpd_register_uri_handler(s_httpd, &u_save);
        httpd_register_uri_handler(s_httpd, &u_204);
        httpd_register_uri_handler(s_httpd, &u_ios);
        httpd_register_uri_handler(s_httpd, &u_win);
        httpd_register_uri_handler(s_httpd, &u_ncsi);
        httpd_register_err_handler(s_httpd, HTTPD_404_NOT_FOUND, http_404_redirect_handler);
    }

    ESP_LOGI(TAG, "SoftAP provisioning started: SSID=%s URL=http://%s",
             ECHOBEAN_PROV_AP_SSID, ECHOBEAN_PROV_AP_IP);
    return 0;
}

int echobean_prov_discover_server(
    char *out_host,
    size_t host_size,
    uint16_t *out_port,
    uint32_t timeout_ms)
{
    if (!out_host || host_size == 0) {
        return -1;
    }
    out_host[0] = '\0';

    if (!s_mdns_initialized) {
        esp_err_t err = mdns_init();
        if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
            ESP_LOGW(TAG, "mdns_init failed: %s", esp_err_to_name(err));
            return -1;
        }
        char mdns_host[48] = "echobean-";
        size_t w = strlen(mdns_host);
        const char *id_src = !echobean_prov_device_id_is_placeholder(s_serial_device_id)
            ? s_serial_device_id
            : "passport";
        for (size_t i = 0; id_src[i] != '\0' && w + 1 < sizeof(mdns_host); ++i) {
            unsigned char ch = (unsigned char)id_src[i];
            if (isalnum(ch) || ch == '-') {
                mdns_host[w++] = (char)tolower(ch);
            }
        }
        mdns_host[w] = '\0';
        (void)mdns_hostname_set((w > 9U) ? mdns_host : "echobean-passport");
        s_mdns_initialized = true;
    }

    mdns_result_t *results = NULL;
    uint32_t wait_ms = (timeout_ms > 0) ? timeout_ms : 3000;
    esp_err_t err = mdns_query_ptr("_echobean", "_tcp", wait_ms, 4, &results);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "mDNS query error: %s", esp_err_to_name(err));
        return -1;
    }
    if (!results) {
        ESP_LOGW(TAG, "mDNS query _echobean._tcp timed out after %lu ms (0 results)",
                 (unsigned long)wait_ms);
        return -1;
    }

    int found = -1;
    uint16_t fallback_port = ECHOBEAN_PROV_DEFAULT_PORT;
    char fallback_host[64] = {0};

    for (mdns_result_t *r = results; r != NULL && found != 0; r = r->next) {
        for (mdns_ip_addr_t *a = r->addr; a != NULL; a = a->next) {
            if (a->addr.type == ESP_IPADDR_TYPE_V4 && a->addr.u_addr.ip4.addr != 0) {
                uint32_t raw_ip = a->addr.u_addr.ip4.addr;
                uint8_t oct0 = (uint8_t)(raw_ip & 0xFFU);
                uint8_t oct1 = (uint8_t)((raw_ip >> 8) & 0xFFU);
                bool is_routable = (oct0 != 127U) && !(oct0 == 169U && oct1 == 254U);
                if (is_routable) {
                    snprintf(out_host, host_size, IPSTR, IP2STR(&(a->addr.u_addr.ip4)));
                    if (out_port) {
                        *out_port = (r->port > 0) ? r->port : ECHOBEAN_PROV_DEFAULT_PORT;
                    }
                    found = 0;
                    break;
                } else if (fallback_host[0] == '\0') {
                    snprintf(fallback_host, sizeof(fallback_host), IPSTR, IP2STR(&(a->addr.u_addr.ip4)));
                    fallback_port = (r->port > 0) ? r->port : ECHOBEAN_PROV_DEFAULT_PORT;
                }
            }
        }
        /* Some mDNS responders (including macOS Bonjour dns-sd in sleep/proxy setups)
         * return SRV hostname + port without inline A records in PTR responses. */
        if (found != 0 && r->hostname != NULL && r->hostname[0] != '\0') {
            esp_ip4_addr_t addr4 = {0};
            if (mdns_query_a(r->hostname, 1500, &addr4) == ESP_OK && addr4.addr != 0) {
                uint8_t oct0 = (uint8_t)(addr4.addr & 0xFFU);
                uint8_t oct1 = (uint8_t)((addr4.addr >> 8) & 0xFFU);
                bool is_routable = (oct0 != 127U) && !(oct0 == 169U && oct1 == 254U);
                if (is_routable) {
                    snprintf(out_host, host_size, IPSTR, IP2STR(&addr4));
                    if (out_port) {
                        *out_port = (r->port > 0) ? r->port : ECHOBEAN_PROV_DEFAULT_PORT;
                    }
                    found = 0;
                    break;
                } else if (fallback_host[0] == '\0') {
                    snprintf(fallback_host, sizeof(fallback_host), IPSTR, IP2STR(&addr4));
                    fallback_port = (r->port > 0) ? r->port : ECHOBEAN_PROV_DEFAULT_PORT;
                }
            }
        }
    }

    if (found != 0 && fallback_host[0] != '\0') {
        snprintf(out_host, host_size, "%s", fallback_host);
        if (out_port) {
            *out_port = fallback_port;
        }
        found = 0;
    }

    mdns_query_results_free(results);
    if (found == 0) {
        ESP_LOGI(TAG, "mDNS discovered _echobean._tcp -> %s:%u",
                 out_host, (unsigned)(out_port ? *out_port : ECHOBEAN_PROV_DEFAULT_PORT));
    } else {
        ESP_LOGW(TAG, "mDNS returned results for _echobean._tcp but no valid IPv4 address");
    }
    return found;
}

static void serial_write_reply_line(const char *reply)
{
    if (!reply) {
        return;
    }
    /* Leading newline isolates ACK even if an ESP_LOG line was mid-flush */
    (void)usb_serial_jtag_write_bytes("\r\n", 2, pdMS_TO_TICKS(100));
    size_t len = strlen(reply);
    size_t sent = 0U;
    while (sent < len) {
        size_t chunk = len - sent;
        if (chunk > 512U) {
            chunk = 512U;
        }
        int w = usb_serial_jtag_write_bytes(reply + sent, chunk, pdMS_TO_TICKS(250));
        if (w <= 0) {
            break;
        }
        sent += (size_t)w;
    }
    (void)usb_serial_jtag_write_bytes("\r\n", 2, pdMS_TO_TICKS(100));
    (void)usb_serial_jtag_wait_tx_done(pdMS_TO_TICKS(250));
}

static void serial_listener_task_fn(void *arg)
{
    (void)arg;

    static char line_buf[1024];
    static char reply_buf[1536];
    size_t line_len = 0;
    bool overflow = false;
    uint8_t rx_buf[64];

    while (true) {
        int n = usb_serial_jtag_read_bytes(rx_buf, sizeof(rx_buf), pdMS_TO_TICKS(50));
        if (n > 0) {
            for (int i = 0; i < n; ++i) {
                char c = (char)rx_buf[i];
                if (c == '\r' || c == '\n') {
                    if (line_len > 0 && !overflow) {
                        line_buf[line_len] = '\0';
                        bool should_save_reboot = false;
                        int rc = echobean_prov_handle_serial_line(
                            line_buf,
                            s_serial_device_id,
                            s_serial_fw_ver,
                            &s_serial_cfg,
                            &should_save_reboot,
                            reply_buf,
                            sizeof(reply_buf));
                        if (rc == 1) {
                            if (should_save_reboot) {
                                if (echobean_prov_save_config(&s_serial_cfg) == 0) {
                                    if (s_serial_evt_cb) {
                                        s_serial_evt_cb(ECHOBEAN_SERIAL_EVT_SAVED, s_serial_evt_ctx);
                                    }
                                    serial_write_reply_line(reply_buf);
                                    vTaskDelay(pdMS_TO_TICKS(500));
                                    esp_restart();
                                } else {
                                    serial_write_reply_line(
                                        "ECHOBEAN_PROV_ACK {\"ok\":false,\"error\":\"nvs_save_failed\"}");
                                }
                            } else {
                                if (s_serial_evt_cb &&
                                    strncmp(reply_buf, "ECHOBEAN_INFO_ACK", 17) == 0) {
                                    s_serial_evt_cb(ECHOBEAN_SERIAL_EVT_PROBED, s_serial_evt_ctx);
                                }
                                serial_write_reply_line(reply_buf);
                            }
                        }
                    }
                    line_len = 0;
                    overflow = false;
                } else if (!overflow) {
                    if (line_len + 1 < sizeof(line_buf)) {
                        line_buf[line_len++] = c;
                    } else {
                        overflow = true;
                    }
                }
            }
        }
    }
}

int echobean_prov_start_serial_listener(
    const char *device_id,
    const char *firmware_version,
    const echobean_prov_config_t *initial_cfg)
{
    if (s_serial_task != NULL) {
        return 0;
    }
    if (!usb_serial_jtag_is_driver_installed()) {
        usb_serial_jtag_driver_config_t usj_cfg = {
            .tx_buffer_size = 2048,
            .rx_buffer_size = 1024,
        };
        esp_err_t err = usb_serial_jtag_driver_install(&usj_cfg);
        if (err != ESP_OK) {
            ESP_LOGW(TAG, "usb_serial_jtag_driver_install failed: %s", esp_err_to_name(err));
            return -1;
        }
        usb_serial_jtag_vfs_use_driver();
    }
    if (!echobean_prov_device_id_is_placeholder(device_id)) {
        snprintf(s_serial_device_id, sizeof(s_serial_device_id), "%s", device_id);
    } else {
        echobean_prov_default_device_id(s_serial_device_id, sizeof(s_serial_device_id));
    }
    if (firmware_version && firmware_version[0] != '\0') {
        snprintf(s_serial_fw_ver, sizeof(s_serial_fw_ver), "%s", firmware_version);
    }
    if (initial_cfg) {
        s_serial_cfg = *initial_cfg;
    } else {
        (void)echobean_prov_load_config(&s_serial_cfg);
    }
    if (echobean_prov_device_id_is_placeholder(s_serial_cfg.device_id)) {
        snprintf(s_serial_cfg.device_id, sizeof(s_serial_cfg.device_id), "%s", s_serial_device_id);
    } else {
        snprintf(s_serial_device_id, sizeof(s_serial_device_id), "%s", s_serial_cfg.device_id);
    }
    BaseType_t ok = xTaskCreate(
        serial_listener_task_fn,
        "eb_serial_prov",
        4608,
        NULL,
        4,
        &s_serial_task);
    if (ok != pdPASS) {
        s_serial_task = NULL;
        ESP_LOGW(TAG, "Failed to start serial provisioning task");
        return -1;
    }
    ESP_LOGI(TAG, "USB-Serial/JTAG provisioning listener ready (interrupt driver)");
    return 0;
}

void echobean_prov_update_serial_identity(
    const char *device_id,
    const echobean_prov_config_t *cfg)
{
    if (cfg) {
        s_serial_cfg = *cfg;
    }
    if (!echobean_prov_device_id_is_placeholder(device_id)) {
        snprintf(s_serial_device_id, sizeof(s_serial_device_id), "%s", device_id);
        snprintf(s_serial_cfg.device_id, sizeof(s_serial_cfg.device_id), "%s", device_id);
    } else if (!echobean_prov_device_id_is_placeholder(s_serial_cfg.device_id)) {
        snprintf(s_serial_device_id, sizeof(s_serial_device_id), "%s", s_serial_cfg.device_id);
    }
}

#else /* Host unit-test stubs */

int echobean_prov_load_config(echobean_prov_config_t *out_cfg)
{
    (void)out_cfg;
    return -1;
}

int echobean_prov_save_config(const echobean_prov_config_t *cfg)
{
    (void)cfg;
    return -1;
}

int echobean_prov_start_softap_portal(const echobean_prov_config_t *current_cfg)
{
    (void)current_cfg;
    return -1;
}

int echobean_prov_discover_server(
    char *out_host,
    size_t host_size,
    uint16_t *out_port,
    uint32_t timeout_ms)
{
    (void)out_host;
    (void)host_size;
    (void)out_port;
    (void)timeout_ms;
    return -1;
}

void echobean_prov_set_serial_event_cb(echobean_serial_event_cb_t cb, void *user_ctx)
{
    (void)cb;
    (void)user_ctx;
}

int echobean_prov_start_serial_listener(
    const char *device_id,
    const char *firmware_version,
    const echobean_prov_config_t *initial_cfg)
{
    (void)device_id;
    (void)firmware_version;
    (void)initial_cfg;
    return -1;
}

void echobean_prov_update_serial_identity(
    const char *device_id,
    const echobean_prov_config_t *cfg)
{
    (void)device_id;
    (void)cfg;
}

#endif /* ESP_PLATFORM */
