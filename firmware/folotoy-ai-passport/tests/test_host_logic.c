#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../main/bsp_pins.h"
#include "../main/echobean_ble_audio.h"
#include "../main/echobean_blufi.h"
#include "../main/echobean_offline_store.h"
#include "../main/echobean_provisioning.h"
#include "../main/echobean_streamer.h"
#include "../main/passport_ui.h"

static void test_adc_ladder_continuous_boundaries(void)
{
    assert(echobean_adc_mv_to_key(-1) == FOLOTOY_KEY_NONE);
    assert(echobean_adc_mv_to_key(0) == FOLOTOY_KEY_UP);
    assert(echobean_adc_mv_to_key(150) == FOLOTOY_KEY_UP);
    assert(echobean_adc_mv_to_key(151) == FOLOTOY_KEY_DOWN);
    assert(echobean_adc_mv_to_key(447) == FOLOTOY_KEY_DOWN);
    assert(echobean_adc_mv_to_key(448) == FOLOTOY_KEY_OK);
    assert(echobean_adc_mv_to_key(1899) == FOLOTOY_KEY_OK);
    assert(echobean_adc_mv_to_key(1900) == FOLOTOY_KEY_NONE);
    assert(echobean_adc_mv_to_key(3300) == FOLOTOY_KEY_NONE);

    /* Ensure zero dead-zone gaps across [0, FOLOTOY_ADC_MV_RELEASE_MIN) */
    for (int mv = 0; mv < FOLOTOY_ADC_MV_RELEASE_MIN; ++mv) {
        assert(echobean_adc_mv_to_key(mv) != FOLOTOY_KEY_NONE);
    }
}

static void test_cw2017_math(void)
{
    assert(echobean_cw2017_soc_from_regs(0, 0) == 0);
    assert(echobean_cw2017_soc_from_regs(82, 0) == 82);
    assert(echobean_cw2017_soc_from_regs(82, 200) == 83);
    assert(echobean_cw2017_soc_from_regs(120, 0) == 100);

    /* 0x3200 = 12800 -> 12800 * 0.3125 mV = 4000.0 mV */
    float mv = echobean_cw2017_vcell_mv_from_regs(0x32, 0x00);
    assert(fabsf(mv - 4000.0f) < 0.01f);

    /* Upper 2 bits masked off (14-bit register) */
    float mv_masked = echobean_cw2017_vcell_mv_from_regs(0xF2, 0x00);
    assert(fabsf(mv_masked - 4000.0f) < 0.01f);
}

static void test_ima_adpcm_encode_and_reset(void)
{
    echobean_ima_adpcm_state_t st;
    echobean_ima_adpcm_reset(&st);
    assert(st.predictor == 0);
    assert(st.step_index == 0);
    assert(!st.has_pending_nibble);

    int16_t pcm[FOLOTOY_AUDIO_FRAME_SAMPLES];
    for (size_t i = 0; i < FOLOTOY_AUDIO_FRAME_SAMPLES; ++i) {
        pcm[i] = (int16_t)(((int32_t)(i % 64) - 32) * 400);
    }
    uint8_t out[FOLOTOY_ADPCM_FRAME_BYTES];
    size_t encoded = echobean_ima_adpcm_encode(&st, pcm, FOLOTOY_AUDIO_FRAME_SAMPLES, out, sizeof(out));
    assert(encoded == FOLOTOY_ADPCM_FRAME_BYTES);
    assert(!st.has_pending_nibble);

    /* Verify silence encoding after reset yields deterministic zero-ish nibbles */
    echobean_ima_adpcm_reset(&st);
    int16_t silence[4] = {0, 0, 0, 0};
    uint8_t sil_out[2] = {0xFF, 0xFF};
    size_t sil_len = echobean_ima_adpcm_encode(&st, silence, 4, sil_out, sizeof(sil_out));
    assert(sil_len == 2);
    assert(sil_out[0] == 0x00);
    assert(sil_out[1] == 0x00);

    /* Verify odd sample count leaves pending nibble until next call */
    echobean_ima_adpcm_reset(&st);
    int16_t one = 1200;
    uint8_t half_out[2] = {0};
    assert(echobean_ima_adpcm_encode(&st, &one, 1, half_out, sizeof(half_out)) == 0);
    assert(st.has_pending_nibble);
    assert(echobean_ima_adpcm_encode(&st, &one, 1, half_out, sizeof(half_out)) == 1);
    assert(!st.has_pending_nibble);
}

static void test_json_builders_and_parsers(void)
{
    echobean_streamer_config_t cfg = {
        .host = "192.168.1.50",
        .port = 8765,
        .device_id = "folotoy-passport-01",
        .device_name = "Passport \"Alpha\"",
        .firmware_version = "1.1.0",
        .auth_token = "tok",
        .chunk_sec = 15,
        .use_adpcm = true,
    };

    char buf[512];
    assert(echobean_build_start_frame_json(buf, sizeof(buf), &cfg, "ft_abc_1", 82) > 0);
    assert(strstr(buf, "\"type\":\"start\"") != NULL);
    assert(strstr(buf, "\"codec\":\"adpcm\"") != NULL);
    assert(strstr(buf, "\"battery_pct\":82") != NULL);
    assert(strstr(buf, "\"device_name\":\"Passport \\\"Alpha\\\"\"") != NULL);

    assert(echobean_build_highlight_frame_json(buf, sizeof(buf), "line1\nline2") > 0);
    assert(strcmp(buf, "{\"type\":\"highlight\",\"note\":\"line1\\nline2\"}") == 0);

    assert(echobean_build_register_json(buf, sizeof(buf), &cfg, -1, "192.168.1.88") > 0);
    assert(strstr(buf, "\"battery_pct\":null") != NULL);
    assert(strstr(buf, "\"psram_kb\":0") != NULL);
    assert(strstr(buf, "\"ip_address\":\"192.168.1.88\"") != NULL);

    assert(echobean_build_heartbeat_json(buf, sizeof(buf), &cfg, 76, "192.168.1.88") > 0);
    assert(strstr(buf, "\"battery_pct\":76") != NULL);

    char tr[256];
    bool hl = false;
    const char *ws_ok =
        "{\"ok\":true,\"event\":\"chunk_committed\",\"seq\":2,\"is_highlight\":true,"
        "\"transcript\":\"Discuss \\\"Echooooo\\\" roadmap\"}";
    assert(echobean_parse_chunk_committed_json(ws_ok, tr, sizeof(tr), &hl) == 0);
    assert(hl == true);
    assert(strcmp(tr, "Discuss \"Echooooo\" roadmap") == 0);

    const char *ws_hl = "{\"ok\":true,\"event\":\"highlight_recorded\"}";
    assert(echobean_parse_chunk_committed_json(ws_hl, tr, sizeof(tr), &hl) != 0);

    char status_buf[32];
    assert(echobean_format_status_text(ECHOBEAN_STATE_IDLE, 0, status_buf, sizeof(status_buf)) > 0);
    assert(strcmp(status_buf, "READY") == 0);
    assert(echobean_format_status_text(ECHOBEAN_STATE_IDLE, 3, status_buf, sizeof(status_buf)) > 0);
    assert(strcmp(status_buf, "3 SAVED") == 0);
    assert(echobean_format_status_text(ECHOBEAN_STATE_OFFLINE_RECORDING, 0, status_buf, sizeof(status_buf)) > 0);
    assert(strcmp(status_buf, "OFFLINE REC") == 0);
    assert(echobean_format_status_text(ECHOBEAN_STATE_BLE_RECORDING, 0, status_buf, sizeof(status_buf)) > 0);
    assert(strcmp(status_buf, "BLE REC") == 0);

    char url_buf[160];
    assert(echobean_build_endpoint_url(url_buf, sizeof(url_buf), "https", "mac.example.com", 443, "/api/ingest/audio") > 0);
    assert(strcmp(url_buf, "https://mac.example.com/api/ingest/audio") == 0);
    assert(echobean_build_endpoint_url(url_buf, sizeof(url_buf), "wss", "mac.example.com", 8443, "/ws/ingest/stream") > 0);
    assert(strcmp(url_buf, "wss://mac.example.com:8443/ws/ingest/stream") == 0);
    assert(echobean_build_endpoint_url(url_buf, sizeof(url_buf), "http", "192.168.1.10", 8765, "/api/devices/register") > 0);
    assert(strcmp(url_buf, "http://192.168.1.10:8765/api/devices/register") == 0);
    assert(echobean_build_endpoint_url(url_buf, sizeof(url_buf), "http", "mac.local", 80, "/health") > 0);
    assert(strcmp(url_buf, "http://mac.local/health") == 0);
}

static void test_provisioning_and_ui_helpers(void)
{
    echobean_prov_config_t p = {0};
    assert(!echobean_prov_has_wifi_creds(&p));
    assert(echobean_prov_host_is_auto(&p));

    snprintf(p.wifi_ssid, sizeof(p.wifi_ssid), "YourWiFiSSID");
    assert(!echobean_prov_has_wifi_creds(&p));

    snprintf(p.wifi_ssid, sizeof(p.wifi_ssid), "Office-2.4G");
    assert(echobean_prov_has_wifi_creds(&p));

    snprintf(p.server_host, sizeof(p.server_host), "auto");
    assert(echobean_prov_host_is_auto(&p));
    snprintf(p.server_host, sizeof(p.server_host), "192.168.31.10");
    assert(!echobean_prov_host_is_auto(&p));

    const char *form = "ssid=My+Home+WiFi&pass=p%40ss%2B123&host=&port=8765&name=My+Passport";
    char val[64];
    assert(echobean_prov_parse_form_field(form, "ssid", val, sizeof(val)));
    assert(strcmp(val, "My Home WiFi") == 0);
    assert(echobean_prov_parse_form_field(form, "pass", val, sizeof(val)));
    assert(strcmp(val, "p@ss+123") == 0);
    assert(echobean_prov_parse_form_field(form, "host", val, sizeof(val)));
    assert(strcmp(val, "") == 0);
    assert(echobean_prov_parse_form_field(form, "port", val, sizeof(val)));
    assert(strcmp(val, "8765") == 0);
    assert(!echobean_prov_parse_form_field(form, "missing", val, sizeof(val)));

    /* Ensure transcript formatter never emits non-ASCII bytes for Montserrat */
    char seg_out[96];
    passport_ui_format_transcript_ascii(2, true, "\xE4\xBB\x8A\xE5\xA4\xA9\xE5\xBC\x80\xE4\xBC\x9A", seg_out, sizeof(seg_out));
    assert(strstr(seg_out, "[STAR]") != NULL);
    assert(strstr(seg_out, "CN") != NULL);
    for (size_t i = 0; seg_out[i] != '\0'; ++i) {
        assert((unsigned char)seg_out[i] >= 0x20U && (unsigned char)seg_out[i] <= 0x7EU);
    }

    passport_ui_format_transcript_ascii(3, false, "Review Q4 OKRs", seg_out, sizeof(seg_out));
    assert(strcmp(seg_out, "#3 Review Q4 OKRs") == 0);

    /* Audio level meter mapping */
    int16_t silence[64] = {0};
    assert(echobean_compute_audio_level_pct(silence, 64) == 0);
    int16_t speech[64];
    for (int i = 0; i < 64; ++i) {
        speech[i] = (i % 2 == 0) ? 2180 : -2180;
    }
    uint8_t mid_lvl = echobean_compute_audio_level_pct(speech, 64);
    assert(mid_lvl >= 45 && mid_lvl <= 55);
    int16_t loud[64];
    for (int i = 0; i < 64; ++i) {
        loud[i] = 12000;
    }
    assert(echobean_compute_audio_level_pct(loud, 64) == 100);
}

static void test_serial_provisioning_protocol(void)
{
    /* 1. Pure JSON string & uint16 parsing helpers (including escapes & nested keys) */
    const char *sample_json =
        "{\"ssid\":\"Home\\\"WiFi\",\"pass\":\"a\\\\b\\nc\",\"nested\":{\"ssid\":\"ignored\"},"
        "\"host\":\"\",\"port\":9001,\"token\":\"tok-123\",\"name\":\"My Passport\"}";
    char sbuf[64];
    uint16_t port = 0;

    assert(echobean_prov_parse_json_string(sample_json, "ssid", sbuf, sizeof(sbuf)));
    assert(strcmp(sbuf, "Home\"WiFi") == 0);
    assert(echobean_prov_parse_json_string(sample_json, "pass", sbuf, sizeof(sbuf)));
    assert(strcmp(sbuf, "a\\b\nc") == 0);
    assert(echobean_prov_parse_json_string(sample_json, "host", sbuf, sizeof(sbuf)));
    assert(strcmp(sbuf, "") == 0);
    assert(echobean_prov_parse_json_uint16(sample_json, "port", &port));
    assert(port == 9001);
    assert(!echobean_prov_parse_json_string(sample_json, "missing_key", sbuf, sizeof(sbuf)));

    /* Port validation edge cases */
    assert(!echobean_prov_parse_json_uint16("{\"port\":70000}", "port", &port));
    assert(!echobean_prov_parse_json_uint16("{\"port\":-1}", "port", &port));
    assert(!echobean_prov_parse_json_uint16("{\"port\":\"abc\"}", "port", &port));

    /* 2. ECHOBEAN_INFO before and after Wi-Fi configured */
    echobean_prov_config_t cfg = {0};
    snprintf(cfg.device_name, sizeof(cfg.device_name), "FoloToy AI Passport");
    char reply[384];
    bool should_save = true;

    assert(echobean_prov_handle_serial_line(
        "  ECHOBEAN_INFO \r\n",
        "folotoy-passport-01",
        "1.2.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(!should_save);
    assert(strncmp(reply, "ECHOBEAN_INFO_ACK ", 18) == 0);
    assert(strstr(reply, "\"ok\":true") != NULL);
    assert(strstr(reply, "\"board\":\"folotoy-ai-passport\"") != NULL);
    assert(strstr(reply, "\"device_id\":\"folotoy-passport-01\"") != NULL);
    assert(strstr(reply, "\"firmware\":\"1.2.0\"") != NULL);
    assert(strstr(reply, "\"mdns\":true") != NULL);
    assert(strstr(reply, "\"has_wifi\":false") != NULL);

    /* 3. Unrecognized serial noise is ignored (returns 0) */
    assert(echobean_prov_handle_serial_line(
        "I (1234) passport_main: Ready",
        "folotoy-passport-01",
        "1.2.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 0);
    assert(!should_save);

    /* 4. ECHOBEAN_PROV missing SSID returns error and leaves cfg untouched */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_PROV {\"ssid\":\"\",\"pass\":\"secret\",\"host\":\"auto\"}",
        "folotoy-passport-01",
        "1.2.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(!should_save);
    assert(strcmp(reply, "ECHOBEAN_PROV_ACK {\"ok\":false,\"error\":\"missing_ssid\"}") == 0);
    assert(!echobean_prov_has_wifi_creds(&cfg));

    /* 5. ECHOBEAN_PROV valid with empty/omitted host defaults host to "auto" and port to 8765 */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_PROV {\"ssid\":\"Studio\\\"2.4G\",\"pass\":\"p\\\\w\",\"host\":\"\",\"port\":0,\"token\":\"t1\",\"name\":\"Living Room\"}",
        "folotoy-passport-01",
        "1.2.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(should_save);
    assert(strcmp(cfg.wifi_ssid, "Studio\"2.4G") == 0);
    assert(strcmp(cfg.wifi_pass, "p\\w") == 0);
    assert(strcmp(cfg.server_host, "auto") == 0);
    assert(cfg.server_port == 8765);
    assert(strcmp(cfg.pairing_token, "t1") == 0);
    assert(strcmp(cfg.device_name, "Living Room") == 0);
    assert(strcmp(reply, "ECHOBEAN_PROV_ACK {\"ok\":true,\"saved\":true,\"rebooting\":true,\"host\":\"auto\"}") == 0);

    /* 6. ECHOBEAN_INFO now reports has_wifi:true */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_INFO",
        "folotoy-passport-01",
        "1.2.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(strstr(reply, "\"has_wifi\":true") != NULL);

    /* 7. ECHOBEAN_PROV with explicit IP & port */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_PROV {\"ssid\":\"HomeNet\",\"pass\":\"pass1234\",\"host\":\"192.168.1.42\",\"port\":8800}",
        "folotoy-passport-01",
        "1.2.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(should_save);
    assert(strcmp(cfg.server_host, "192.168.1.42") == 0);
    assert(cfg.server_port == 8800);
    assert(strcmp(reply, "ECHOBEAN_PROV_ACK {\"ok\":true,\"saved\":true,\"rebooting\":true,\"host\":\"192.168.1.42\"}") == 0);

    /* 8. BLUFI credential merge preserves mDNS auto-discovery & device metadata */
    assert(strncmp(ECHOBEAN_BLUFI_DEVICE_NAME, "BLUFI", 5) == 0);
    echobean_prov_config_t blufi_base = {0};
    snprintf(blufi_base.pairing_token, sizeof(blufi_base.pairing_token), "tok-blufi");
    echobean_prov_config_t blufi_merged = {0};
    echobean_blufi_merge_wifi_creds(&blufi_base, "Cafe-2.4G", "coffee99", &blufi_merged);
    assert(strcmp(blufi_merged.wifi_ssid, "Cafe-2.4G") == 0);
    assert(strcmp(blufi_merged.wifi_pass, "coffee99") == 0);
    assert(strcmp(blufi_merged.server_host, "auto") == 0);
    assert(blufi_merged.server_port == ECHOBEAN_PROV_DEFAULT_PORT);
    assert(strcmp(blufi_merged.pairing_token, "tok-blufi") == 0);
    assert(strcmp(blufi_merged.device_name, "FoloToy AI Passport") == 0);
}

static void test_multi_wifi_and_endpoint_url_parsing(void)
{
    /* 1. Multi-Wi-Fi backup slots in ECHOBEAN_PROV JSON */
    echobean_prov_config_t cfg = {0};
    char reply[384];
    bool should_save = false;
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_PROV {\"ssid\":\"HomeWiFi\",\"pass\":\"home123\","
        "\"ssid1\":\"OfficeWiFi\",\"pass1\":\"off456\","
        "\"ssid2\":\"iPhoneHotspot\",\"pass2\":\"hot789\","
        "\"host\":\"https://mac.example.com\",\"port\":8765,\"token\":\"t-sec\"}",
        "folotoy-passport-01",
        "1.4.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(should_save);
    assert(strcmp(cfg.wifi_ssid, "HomeWiFi") == 0);
    assert(strcmp(cfg.wifi_pass, "home123") == 0);
    assert(strcmp(cfg.wifi_backup_ssid[0], "OfficeWiFi") == 0);
    assert(strcmp(cfg.wifi_backup_pass[0], "off456") == 0);
    assert(strcmp(cfg.wifi_backup_ssid[1], "iPhoneHotspot") == 0);
    assert(strcmp(cfg.wifi_backup_pass[1], "hot789") == 0);
    assert(strcmp(cfg.server_host, "https://mac.example.com") == 0);

    const char *ssids[ECHOBEAN_PROV_MAX_WIFI_SLOTS] = {0};
    const char *passes[ECHOBEAN_PROV_MAX_WIFI_SLOTS] = {0};
    assert(echobean_prov_get_wifi_slots(&cfg, ssids, passes) == 3);
    assert(strcmp(ssids[0], "HomeWiFi") == 0 && strcmp(passes[0], "home123") == 0);
    assert(strcmp(ssids[1], "OfficeWiFi") == 0 && strcmp(passes[1], "off456") == 0);
    assert(strcmp(ssids[2], "iPhoneHotspot") == 0 && strcmp(passes[2], "hot789") == 0);

    /* Deduplication & backup-only config */
    echobean_prov_config_t dedup = {0};
    snprintf(dedup.wifi_backup_ssid[0], sizeof(dedup.wifi_backup_ssid[0]), "CafeNet");
    snprintf(dedup.wifi_backup_ssid[1], sizeof(dedup.wifi_backup_ssid[1]), "CafeNet");
    assert(echobean_prov_has_wifi_creds(&dedup));
    assert(echobean_prov_get_wifi_slots(&dedup, ssids, passes) == 1);
    assert(strcmp(ssids[0], "CafeNet") == 0);

    /* Form field parsing of optional backup Wi-Fi slots */
    const char *form = "ssid=Home&pass=p0&ssid1=Office+5F&pass1=p1&ssid2=My+iPhone&pass2=p2";
    char fval[64];
    assert(echobean_prov_parse_form_field(form, "ssid1", fval, sizeof(fval)) && strcmp(fval, "Office 5F") == 0);
    assert(echobean_prov_parse_form_field(form, "pass1", fval, sizeof(fval)) && strcmp(fval, "p1") == 0);
    assert(echobean_prov_parse_form_field(form, "ssid2", fval, sizeof(fval)) && strcmp(fval, "My iPhone") == 0);
    assert(echobean_prov_parse_form_field(form, "pass2", fval, sizeof(fval)) && strcmp(fval, "p2") == 0);

    /* 2. Endpoint URL / tunnel parsing */
    char host[96];
    uint16_t port = 0;
    bool use_tls = true;

    assert(!echobean_prov_parse_endpoint_url("auto", 8765, host, sizeof(host), &port, &use_tls));
    assert(!use_tls && port == 8765 && host[0] == '\0');
    assert(!echobean_prov_parse_endpoint_url("  AUTO  ", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url("", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url(NULL, 8765, host, sizeof(host), &port, &use_tls));

    assert(echobean_prov_parse_endpoint_url("192.168.1.10", 8765, host, sizeof(host), &port, &use_tls));
    assert(strcmp(host, "192.168.1.10") == 0 && port == 8765 && !use_tls);

    assert(echobean_prov_parse_endpoint_url("100.64.0.5:8765", 9999, host, sizeof(host), &port, &use_tls));
    assert(strcmp(host, "100.64.0.5") == 0 && port == 8765 && !use_tls);

    assert(echobean_prov_parse_endpoint_url("https://mac.example.com", 8765, host, sizeof(host), &port, &use_tls));
    assert(strcmp(host, "mac.example.com") == 0 && port == 443 && use_tls);

    assert(echobean_prov_parse_endpoint_url("HTTPS://mac.example.com/api/v1", 8765, host, sizeof(host), &port, &use_tls));
    assert(strcmp(host, "mac.example.com") == 0 && port == 443 && use_tls);

    assert(echobean_prov_parse_endpoint_url("wss://mac.example.com:8443/ws/ingest/stream", 8765, host, sizeof(host), &port, &use_tls));
    assert(strcmp(host, "mac.example.com") == 0 && port == 8443 && use_tls);

    assert(echobean_prov_parse_endpoint_url("http://192.168.1.20:9000/", 8765, host, sizeof(host), &port, &use_tls));
    assert(strcmp(host, "192.168.1.20") == 0 && port == 9000 && !use_tls);

    assert(echobean_prov_parse_endpoint_url("http://mac.local", 8765, host, sizeof(host), &port, &use_tls));
    assert(strcmp(host, "mac.local") == 0 && port == 80 && !use_tls);

    /* Malformed URLs rejected cleanly */
    assert(!echobean_prov_parse_endpoint_url("https://", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url("https://:443", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url("host:0", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url("host:70000", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url("host:abc", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url("ftp://example.com", 8765, host, sizeof(host), &port, &use_tls));
    assert(!echobean_prov_parse_endpoint_url("bad host", 8765, host, sizeof(host), &port, &use_tls));
}

static void test_offline_flash_store(void)
{
    /* 4 slots x 12 KB (3 flash sectors per slot) -> exercises multi-sector erase & wrap-around */
    enum { TEST_SLOTS = 4, TEST_SLOT_SIZE = 12288 };
    static uint8_t flash_mem[TEST_SLOTS * TEST_SLOT_SIZE];

    assert(echobean_offline_host_set_storage(flash_mem, sizeof(flash_mem), TEST_SLOT_SIZE, TEST_SLOTS, true) == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_init() == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == 0);
    assert(echobean_offline_slot_capacity_bytes() == TEST_SLOT_SIZE - ECHOBEAN_OFFLINE_HEADER_SIZE);

    echobean_offline_slot_info_t info;
    assert(echobean_offline_peek_oldest(&info) == ECHOBEAN_OFFLINE_ERR_EMPTY);
    assert(echobean_offline_pop_oldest() == ECHOBEAN_OFFLINE_ERR_EMPTY);

    /* 1. Write a multi-sector payload (6000 B across 2 sectors) with mid-recording highlight */
    uint8_t pattern1[6000];
    for (size_t i = 0; i < sizeof(pattern1); ++i) {
        pattern1[i] = (uint8_t)((i * 37U + 13U) & 0xFFU);
    }
    assert(echobean_offline_begin_slot(false) == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_is_recording());
    for (size_t off = 0; off < sizeof(pattern1); off += 960) {
        size_t chunk = (sizeof(pattern1) - off > 960) ? 960 : (sizeof(pattern1) - off);
        assert(echobean_offline_append_adpcm(pattern1 + off, chunk) == (int)chunk);
    }
    echobean_offline_mark_highlight();
    assert(echobean_offline_active_bytes() == sizeof(pattern1));
    assert(echobean_offline_commit_slot() == ECHOBEAN_OFFLINE_OK);
    assert(!echobean_offline_is_recording());
    assert(echobean_offline_pending_count() == 1);

    /* Verify slot full rejection without corrupting active slot */
    assert(echobean_offline_begin_slot(false) == ECHOBEAN_OFFLINE_OK);
    uint8_t small[512];
    memset(small, 0x5A, sizeof(small));
    assert(echobean_offline_append_adpcm(small, sizeof(small)) == 512);
    assert(echobean_offline_append_adpcm(small, TEST_SLOT_SIZE) == ECHOBEAN_OFFLINE_ERR_SLOT_FULL);
    assert(echobean_offline_commit_slot() == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == 2);

    /* Read back slot 1 chunk-by-chunk and verify exact byte integrity */
    assert(echobean_offline_peek_oldest(&info) == ECHOBEAN_OFFLINE_OK);
    assert(info.seq == 1);
    assert(info.is_highlight == true);
    assert(info.sample_rate == ECHOBEAN_OFFLINE_SAMPLE_RATE);
    assert(info.data_len == sizeof(pattern1));

    uint8_t readback[6000];
    size_t got_total = 0;
    while (got_total < info.data_len) {
        int r = echobean_offline_read_chunk(info.slot_index, got_total, readback + got_total, 777);
        assert(r > 0);
        got_total += (size_t)r;
    }
    assert(got_total == sizeof(pattern1));
    assert(memcmp(readback, pattern1, sizeof(pattern1)) == 0);
    assert(echobean_offline_read_chunk(info.slot_index, got_total, readback, 16) == 0);

    /* 2. Simulate reboot (re-init on same backing flash) -> persistence & seq continuity */
    assert(echobean_offline_init() == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == 2);

    /* 3. Simulate power loss mid-recording (begin + append without commit) -> ignored on reboot */
    assert(echobean_offline_begin_slot(false) == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_append_adpcm(small, sizeof(small)) == 512);
    /* Reboot without commit_slot() */
    assert(echobean_offline_init() == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == 2);

    /* 4. Fill remaining slots and trigger ring-buffer wrap-around (seqs 3, 4, 5, 6) */
    for (uint8_t tag = 3; tag <= 6; ++tag) {
        uint8_t payload[1024];
        memset(payload, tag, sizeof(payload));
        assert(echobean_offline_begin_slot((tag % 2U) == 0) == ECHOBEAN_OFFLINE_OK);
        assert(echobean_offline_append_adpcm(payload, sizeof(payload)) == (int)sizeof(payload));
        assert(echobean_offline_commit_slot() == ECHOBEAN_OFFLINE_OK);
    }
    /* Capacity is 4 slots -> oldest 2 slots (seq 1 and seq 2) were overwritten */
    assert(echobean_offline_pending_count() == TEST_SLOTS);
    assert(echobean_offline_init() == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == TEST_SLOTS);

    assert(echobean_offline_peek_oldest(&info) == ECHOBEAN_OFFLINE_OK);
    assert(info.seq == 3);
    uint8_t check_buf[1024];
    assert(echobean_offline_read_chunk(info.slot_index, 0, check_buf, sizeof(check_buf)) == (int)sizeof(check_buf));
    for (size_t i = 0; i < sizeof(check_buf); ++i) {
        assert(check_buf[i] == 3);
    }

    /* 5. Corrupt 1 byte inside oldest slot (seq 3) and verify CRC32 rejects it on reboot */
    size_t corrupt_offset = (size_t)info.slot_index * TEST_SLOT_SIZE + ECHOBEAN_OFFLINE_HEADER_SIZE + 100U;
    flash_mem[corrupt_offset] ^= 0x01U;
    assert(echobean_offline_init() == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == TEST_SLOTS - 1U);

    /* 6. Pop remaining slots in strict FIFO order (seqs 4, 5, 6) */
    uint32_t expected_seq = 4;
    while (echobean_offline_pending_count() > 0) {
        assert(echobean_offline_peek_oldest(&info) == ECHOBEAN_OFFLINE_OK);
        assert(info.seq == expected_seq);
        assert(info.is_highlight == ((expected_seq % 2U) == 0));
        assert(echobean_offline_pop_oldest() == ECHOBEAN_OFFLINE_OK);
        expected_seq++;
    }
    assert(expected_seq == 7);
    assert(echobean_offline_peek_oldest(&info) == ECHOBEAN_OFFLINE_ERR_EMPTY);

    /* Reboot after draining confirms all slots remain cleared, AND seq remains monotonic (>= 7) */
    assert(echobean_offline_init() == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == 0);

    /* 7. Monotonic seq survives full drain + reboot, plus USB serial offline sync protocol */
    char ser_reply[1536];
    bool ser_reboot = false;
    echobean_prov_config_t dummy_cfg = {0};
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_OFFLINE_PEEK",
        "folotoy-passport-01",
        "1.5.0",
        &dummy_cfg,
        &ser_reboot,
        ser_reply,
        sizeof(ser_reply)) == 1);
    assert(strstr(ser_reply, "\"ok\":true") != NULL && strstr(ser_reply, "\"empty\":true") != NULL);

    const uint8_t usb_sample[9] = {0x01, 0x02, 0x03, 0x10, 0x20, 0x30, 0xAA, 0x55, 0xFF};
    assert(echobean_offline_begin_slot(true) == ECHOBEAN_OFFLINE_OK);
    /* Active recording blocks USB PEEK/READ/POP cleanly */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_OFFLINE_PEEK",
        "folotoy-passport-01",
        "1.5.0",
        &dummy_cfg,
        &ser_reboot,
        ser_reply,
        sizeof(ser_reply)) == 1);
    assert(strstr(ser_reply, "\"recording_active\"") != NULL);

    assert(echobean_offline_append_adpcm(usb_sample, sizeof(usb_sample)) == (int)sizeof(usb_sample));
    assert(echobean_offline_commit_slot() == ECHOBEAN_OFFLINE_OK);

    assert(echobean_offline_begin_slot(false) == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_append_adpcm(small, 16) == 16);
    assert(echobean_offline_commit_slot() == ECHOBEAN_OFFLINE_OK);

    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_INFO",
        "folotoy-passport-01",
        "1.5.0",
        &dummy_cfg,
        &ser_reboot,
        ser_reply,
        sizeof(ser_reply)) == 1);
    assert(strstr(ser_reply, "\"offline_pending\":2") != NULL);

    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_OFFLINE_PEEK",
        "folotoy-passport-01",
        "1.5.0",
        &dummy_cfg,
        &ser_reboot,
        ser_reply,
        sizeof(ser_reply)) == 1);
    assert(strstr(ser_reply, "\"seq\":7") != NULL);
    assert(strstr(ser_reply, "\"data_len\":9") != NULL);
    assert(strstr(ser_reply, "\"hl\":true") != NULL);

    /* Base64 of {0x01,0x02,0x03,0x10,0x20,0x30,0xAA,0x55,0xFF} = "AQIDECAwrFX/" */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_OFFLINE_READ 7 0 64",
        "folotoy-passport-01",
        "1.5.0",
        &dummy_cfg,
        &ser_reboot,
        ser_reply,
        sizeof(ser_reply)) == 1);
    assert(strstr(ser_reply, "\"len\":9") != NULL);
    assert(strstr(ser_reply, "\"data\":\"AQIDECAwqlX/\"") != NULL);

    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_OFFLINE_POP 8",
        "folotoy-passport-01",
        "1.5.0",
        &dummy_cfg,
        &ser_reboot,
        ser_reply,
        sizeof(ser_reply)) == 1);
    assert(strstr(ser_reply, "\"seq_mismatch\"") != NULL);
    assert(echobean_offline_pending_count() == 2);

    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_OFFLINE_POP 7",
        "folotoy-passport-01",
        "1.5.0",
        &dummy_cfg,
        &ser_reboot,
        ser_reply,
        sizeof(ser_reply)) == 1);
    assert(strstr(ser_reply, "\"popped_seq\":7") != NULL);
    assert(strstr(ser_reply, "\"pending\":1") != NULL);
    assert(echobean_offline_pop_if_seq(8) == ECHOBEAN_OFFLINE_OK);
    assert(echobean_offline_pending_count() == 0);
}

static void test_ble_audio_relay_protocol(void)
{
    /* 1. Session Start (0x02), Session End (0x03), Highlight (0x04) packet framing */
    char json_buf[128];
    int jlen = echobean_ble_build_session_start_json(json_buf, sizeof(json_buf), "1.5.0");
    assert(jlen > 0);
    assert(strcmp(json_buf, "{\"sr\":16000,\"codec\":\"adpcm\",\"fw\":\"1.5.0\"}") == 0);

    uint8_t ctrl_pkt[ECHOBEAN_BLE_MAX_PKT_BYTES];
    size_t clen = echobean_ble_pack_control_pkt(
        ECHOBEAN_BLE_PKT_SESSION_START,
        0x0102U,
        ECHOBEAN_BLE_FLAG_ADPCM_16K,
        (const uint8_t *)json_buf,
        (size_t)jlen,
        ctrl_pkt,
        sizeof(ctrl_pkt));
    assert(clen == 4U + (size_t)jlen);
    assert(ctrl_pkt[0] == 0x02U);
    assert(ctrl_pkt[1] == 0x02U && ctrl_pkt[2] == 0x01U); /* little-endian seq */
    assert(ctrl_pkt[3] == ECHOBEAN_BLE_FLAG_ADPCM_16K);
    assert(memcmp(ctrl_pkt + 4, json_buf, (size_t)jlen) == 0);

    jlen = echobean_ble_build_session_end_json(json_buf, sizeof(json_buf), true, 16000U, 2000U);
    assert(jlen > 0);
    assert(strcmp(json_buf, "{\"hl\":1,\"bytes\":16000,\"dur_ms\":2000}") == 0);
    clen = echobean_ble_pack_control_pkt(
        ECHOBEAN_BLE_PKT_SESSION_END,
        0x00FFU,
        ECHOBEAN_BLE_FLAG_HIGHLIGHT | ECHOBEAN_BLE_FLAG_ADPCM_16K,
        (const uint8_t *)json_buf,
        (size_t)jlen,
        ctrl_pkt,
        sizeof(ctrl_pkt));
    assert(clen == 4U + (size_t)jlen);
    assert(ctrl_pkt[0] == 0x03U);
    assert(ctrl_pkt[1] == 0xFFU && ctrl_pkt[2] == 0x00U);
    assert(ctrl_pkt[3] == (ECHOBEAN_BLE_FLAG_HIGHLIGHT | ECHOBEAN_BLE_FLAG_ADPCM_16K));

    clen = echobean_ble_pack_control_pkt(
        ECHOBEAN_BLE_PKT_HIGHLIGHT,
        7U,
        ECHOBEAN_BLE_FLAG_HIGHLIGHT | ECHOBEAN_BLE_FLAG_ADPCM_16K,
        NULL,
        0,
        ctrl_pkt,
        sizeof(ctrl_pkt));
    assert(clen == 4U);
    assert(ctrl_pkt[0] == 0x04U && ctrl_pkt[1] == 7U && ctrl_pkt[2] == 0U);

    /* Reject unsupported control packet type */
    assert(echobean_ble_pack_control_pkt(0x01U, 0, 0, NULL, 0, ctrl_pkt, sizeof(ctrl_pkt)) == 0);

    /* Telemetry JSON formatting */
    jlen = echobean_ble_build_telemetry_json(json_buf, sizeof(json_buf), 88, false, 0, "1.5.0");
    assert(jlen > 0);
    assert(strcmp(json_buf, "{\"bat\":88,\"rec\":false,\"offline\":0,\"fw\":\"1.5.0\"}") == 0);
    jlen = echobean_ble_build_telemetry_json(json_buf, sizeof(json_buf), 120, true, 3, "1.5.0");
    assert(jlen > 0);
    assert(strcmp(json_buf, "{\"bat\":100,\"rec\":true,\"offline\":3,\"fw\":\"1.5.0\"}") == 0);

    /* 2. Self-decoding 0x01 IMA-ADPCM frames (320 samples -> 168 B) + packet-loss immunity */
    int16_t pcm_all[ECHOBEAN_BLE_AUDIO_FRAME_SAMPLES * 3];
    for (size_t i = 0; i < ECHOBEAN_BLE_AUDIO_FRAME_SAMPLES * 3; ++i) {
        double angle = (double)i * 0.17;
        pcm_all[i] = (int16_t)(sin(angle) * 14000.0);
    }

    echobean_ima_adpcm_state_t enc_st;
    echobean_ima_adpcm_reset(&enc_st);

    uint8_t pkt0[ECHOBEAN_BLE_AUDIO_PKT_BYTES];
    uint8_t pkt1[ECHOBEAN_BLE_AUDIO_PKT_BYTES];
    uint8_t pkt2[ECHOBEAN_BLE_AUDIO_PKT_BYTES];

    size_t l0 = echobean_ble_pack_audio_frame(&enc_st, 10U, false, pcm_all, 320U, pkt0, sizeof(pkt0));
    size_t l1 = echobean_ble_pack_audio_frame(&enc_st, 11U, false, pcm_all + 320, 320U, pkt1, sizeof(pkt1));
    int16_t expected_pred2 = (int16_t)enc_st.predictor;
    uint8_t expected_idx2 = (uint8_t)enc_st.step_index;
    size_t l2 = echobean_ble_pack_audio_frame(&enc_st, 12U, true, pcm_all + 640, 320U, pkt2, sizeof(pkt2));

    assert(l0 == ECHOBEAN_BLE_AUDIO_PKT_BYTES);
    assert(l1 == ECHOBEAN_BLE_AUDIO_PKT_BYTES);
    assert(l2 == ECHOBEAN_BLE_AUDIO_PKT_BYTES);
    assert(pkt0[0] == 0x01U && pkt0[3] == ECHOBEAN_BLE_FLAG_ADPCM_16K);
    assert(pkt2[0] == 0x01U && pkt2[3] == (ECHOBEAN_BLE_FLAG_ADPCM_16K | ECHOBEAN_BLE_FLAG_HIGHLIGHT));

    /* Verify packet 2 carries exact pre-frame IMA-ADPCM predictor & step_index */
    int16_t hdr_pred2 = (int16_t)((uint16_t)pkt2[4] | ((uint16_t)pkt2[5] << 8));
    assert(hdr_pred2 == expected_pred2);
    assert(pkt2[6] == expected_idx2);
    assert(pkt2[7] == 0U);

    /* Decode pkt0 + pkt1 + pkt2 continuously as reference */
    echobean_ima_adpcm_state_t ref_dec;
    echobean_ima_adpcm_reset(&ref_dec);
    int16_t ref_pcm0[320], ref_pcm1[320], ref_pcm2[320];
    assert(echobean_ima_adpcm_decode(&ref_dec, pkt0 + 8, 160U, ref_pcm0, 320U) == 320U);
    assert(echobean_ima_adpcm_decode(&ref_dec, pkt1 + 8, 160U, ref_pcm1, 320U) == 320U);
    assert(echobean_ima_adpcm_decode(&ref_dec, pkt2 + 8, 160U, ref_pcm2, 320U) == 320U);

    /* Drop pkt0 & pkt1 completely -> decode pkt2 standalone and verify BIT-EXACT match! */
    uint16_t dec_seq = 0;
    uint8_t dec_flags = 0;
    int16_t solo_pcm2[320];
    assert(echobean_ble_decode_audio_frame(pkt2, l2, &dec_seq, &dec_flags, solo_pcm2, 320U) == 320U);
    assert(dec_seq == 12U);
    assert(dec_flags == (ECHOBEAN_BLE_FLAG_ADPCM_16K | ECHOBEAN_BLE_FLAG_HIGHLIGHT));
    assert(memcmp(solo_pcm2, ref_pcm2, sizeof(ref_pcm2)) == 0);

    /* Verify pre-encoded offline-flash drain state advancing matches live encoder byte-for-byte */
    echobean_ima_adpcm_state_t adv_st;
    echobean_ima_adpcm_reset(&adv_st);
    assert(echobean_ima_adpcm_decode(&adv_st, pkt0 + 8, 160U, NULL, 0) == 320U);
    assert(echobean_ima_adpcm_decode(&adv_st, pkt1 + 8, 160U, NULL, 0) == 320U);
    uint8_t re_pkt2[ECHOBEAN_BLE_AUDIO_PKT_BYTES];
    size_t rl2 = echobean_ble_pack_preencoded_audio_frame(
        (int16_t)adv_st.predictor,
        (uint8_t)adv_st.step_index,
        12U,
        true,
        pkt2 + 8,
        160U,
        re_pkt2,
        sizeof(re_pkt2));
    assert(rl2 == l2);
    assert(memcmp(re_pkt2, pkt2, l2) == 0);

    /* 3. iPhone Control characteristic JSON command parsing */
    assert(echobean_ble_parse_control_cmd("{\"cmd\":\"start\"}", 15) == ECHOBEAN_BLE_CMD_START);
    assert(echobean_ble_parse_control_cmd("{\"cmd\":\"stop\"}", 14) == ECHOBEAN_BLE_CMD_STOP);
    assert(echobean_ble_parse_control_cmd("{\"cmd\":\"highlight\"}", 19) == ECHOBEAN_BLE_CMD_HIGHLIGHT);
    assert(echobean_ble_parse_control_cmd("{\"cmd\":\"status\"}", 16) == ECHOBEAN_BLE_CMD_STATUS);
    assert(echobean_ble_parse_control_cmd(" { \"cmd\" : \"start\" } ", 21) == ECHOBEAN_BLE_CMD_START);

    /* Non-NUL-terminated bounded slice */
    const char non_nul[15] = {'{','"','c','m','d','"',':','"','s','t','o','p','"','}','X'};
    assert(echobean_ble_parse_control_cmd(non_nul, 14) == ECHOBEAN_BLE_CMD_STOP);

    /* Aborted BLE session end + offline slot start JSON */
    char abort_end[96];
    assert(echobean_ble_build_session_end_aborted_json(abort_end, sizeof(abort_end)) > 0);
    assert(strcmp(abort_end, "{\"hl\":0,\"bytes\":0,\"dur_ms\":0,\"reason\":\"aborted\"}") == 0);

    char offline_start[160];
    assert(echobean_ble_build_offline_start_json(offline_start, sizeof(offline_start), "1.6.0", 42U, 0x0A1B2C3DU) > 0);
    assert(strcmp(
        offline_start,
        "{\"sr\":16000,\"codec\":\"adpcm\",\"fw\":\"1.6.0\",\"session_id\":\"offline_s42\",\"seq\":42,\"crc32\":\"0a1b2c3d\"}") == 0);

    /* Extended wireless sync & BLE provisioning commands */
    assert(echobean_ble_parse_control_cmd("{\"cmd\":\"wifi_mode\"}", 19) == ECHOBEAN_BLE_CMD_WIFI_MODE);
    assert(echobean_ble_parse_control_cmd("{\"cmd\":\"drain\"}", 15) == ECHOBEAN_BLE_CMD_DRAIN);
    const char *set_cfg = "{\"cmd\":\"set_config\",\"ssid\":\"Office5G\",\"pass\":\"secret\",\"host\":\"10.128.100.27\",\"port\":8766}";
    assert(echobean_ble_parse_control_cmd(set_cfg, strlen(set_cfg)) == ECHOBEAN_BLE_CMD_SET_CONFIG);
    const char *set_cfg_reversed = "{\"ssid\":\"Lab\",\"cmd\":\"set_config\",\"port\":8766}";
    assert(echobean_ble_parse_control_cmd(set_cfg_reversed, strlen(set_cfg_reversed)) == ECHOBEAN_BLE_CMD_SET_CONFIG);

    /* Unknown / malformed commands */
    assert(echobean_ble_parse_control_cmd("{\"cmd\":\"reboot\"}", 16) == ECHOBEAN_BLE_CMD_UNKNOWN);
    assert(echobean_ble_parse_control_cmd("{\"foo\":\"start\"}", 15) == ECHOBEAN_BLE_CMD_UNKNOWN);
    assert(echobean_ble_parse_control_cmd("", 0) == ECHOBEAN_BLE_CMD_UNKNOWN);
    assert(echobean_ble_parse_control_cmd(NULL, 10) == ECHOBEAN_BLE_CMD_UNKNOWN);
}

static void test_mac_device_id_and_ble_reassembly(void)
{
    /* 1. MAC-derived device_id formatting and legacy placeholder detection */
    const uint8_t mac1[6] = {0x7C, 0xDF, 0xA1, 0x0A, 0xB2, 0x3F};
    char mac_id[48] = {0};
    echobean_prov_format_mac_device_id(mac1, mac_id, sizeof(mac_id));
    assert(strcmp(mac_id, "passport-0ab23f") == 0);

    assert(echobean_prov_device_id_is_placeholder(NULL));
    assert(echobean_prov_device_id_is_placeholder(""));
    assert(echobean_prov_device_id_is_placeholder("   "));
    assert(echobean_prov_device_id_is_placeholder("folotoy-passport-01"));
    assert(!echobean_prov_device_id_is_placeholder("passport-0ab23f"));
    assert(!echobean_prov_device_id_is_placeholder("passport-desk-2"));

    /* 2. ECHOBEAN_PROV custom device_id, preservation when omitted, and ECHOBEAN_INFO */
    echobean_prov_config_t cfg = {0};
    snprintf(cfg.device_id, sizeof(cfg.device_id), "passport-0ab23f");
    char reply[512];
    bool should_save = false;

    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_INFO",
        "folotoy-passport-01",
        "1.6.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(strstr(reply, "\"device_id\":\"passport-0ab23f\"") != NULL);

    /* Omitting device_id preserves existing cfg.device_id */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_PROV {\"ssid\":\"HomeNet\",\"pass\":\"pass1234\",\"host\":\"auto\"}",
        "passport-0ab23f",
        "1.6.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(should_save);
    assert(strcmp(cfg.device_id, "passport-0ab23f") == 0);

    /* Specifying custom device_id updates cfg.device_id and ECHOBEAN_INFO */
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_PROV {\"ssid\":\"HomeNet\",\"pass\":\"pass1234\",\"device_id\":\"  studio-bean-2  \"}",
        "passport-0ab23f",
        "1.6.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(should_save);
    assert(strcmp(cfg.device_id, "studio-bean-2") == 0);
    assert(echobean_prov_handle_serial_line(
        "ECHOBEAN_INFO",
        "passport-0ab23f",
        "1.6.0",
        &cfg,
        &should_save,
        reply,
        sizeof(reply)) == 1);
    assert(strstr(reply, "\"device_id\":\"studio-bean-2\"") != NULL);

    /* SoftAP form device_id parsing */
    char form_id[48] = {0};
    assert(echobean_prov_parse_form_field("ssid=Home&device_id=passport-c0ffee&port=8765", "device_id", form_id, sizeof(form_id)));
    assert(strcmp(form_id, "passport-c0ffee") == 0);

    /* 3. BLE multi-chunk long JSON reassembly (>244B / >384B, up to 768B) */
    const char *long_cfg =
        "{\"ssid\":\"VeryLongEnterpriseCampusWiFi_Building4_24GHz\","
        "\"pass\":\"SuperSecret}WithBrace\\\"AndSlash_LongPassword99\","
        "\"ssid1\":\"BackupHotspotNetworkName_iPhone16ProMax\",\"pass1\":\"BackupPass99887766\","
        "\"ssid2\":\"HomeStudioMeshNetwork_24GHz\",\"pass2\":\"HomeMeshPass123456\","
        "\"host\":\"https://echooooo-macbook-pro.tail123456.ts.net\","
        "\"port\":443,"
        "\"token\":\"echobean_tok_0123456789abcdef0123456789abcdef0123456789\","
        "\"device_id\":\"passport-0ab23f\","
        "\"name\":\"FoloToy Studio Passport\","
        "\"reboot_wifi\":true,"
        "\"cmd\":\"set_config\"}";
    size_t long_len = strlen(long_cfg);
    assert(long_len > 384U && long_len < ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES);

    echobean_ble_ctrl_reasm_t r;
    echobean_ble_ctrl_reasm_reset(&r);
    char out_json[ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES + 1U];
    size_t out_len = 0;

    /* Feed in 20-byte chunks (worst-case BLE default MTU 23 -> 20B ATT payload) */
    size_t off = 0;
    int64_t t_ms = 1000;
    int rc = 0;
    while (off < long_len) {
        size_t take = (long_len - off > 20U) ? 20U : (long_len - off);
        rc = echobean_ble_ctrl_reasm_feed(
            &r,
            long_cfg + off,
            take,
            t_ms,
            out_json,
            sizeof(out_json),
            &out_len);
        off += take;
        t_ms += 15;
        if (off < long_len) {
            assert(rc == 0);
        } else {
            assert(rc == 1);
        }
    }
    assert(out_len == long_len);
    assert(strcmp(out_json, long_cfg) == 0);
    assert(echobean_ble_parse_control_cmd(out_json, out_len) == ECHOBEAN_BLE_CMD_SET_CONFIG);

    char parsed_host[96] = {0};
    char parsed_pass[65] = {0};
    char parsed_dev[48] = {0};
    assert(echobean_prov_parse_json_string(out_json, "host", parsed_host, sizeof(parsed_host)));
    assert(strcmp(parsed_host, "https://echooooo-macbook-pro.tail123456.ts.net") == 0);
    assert(echobean_prov_parse_json_string(out_json, "pass", parsed_pass, sizeof(parsed_pass)));
    assert(strcmp(parsed_pass, "SuperSecret}WithBrace\"AndSlash_LongPassword99") == 0);
    assert(echobean_prov_parse_json_string(out_json, "device_id", parsed_dev, sizeof(parsed_dev)));
    assert(strcmp(parsed_dev, "passport-0ab23f") == 0);

    /* Single-packet newline-terminated command cleanly ignores trailing newline */
    rc = echobean_ble_ctrl_reasm_feed(&r, "{\"cmd\":\"start\"}\n", 16U, 2000, out_json, sizeof(out_json), &out_len);
    assert(rc == 1 && strcmp(out_json, "{\"cmd\":\"start\"}") == 0);
    assert(echobean_ble_parse_control_cmd(out_json, out_len) == ECHOBEAN_BLE_CMD_START);

    /* Timeout reset (>5000ms discards abandoned partial chunk before next command) */
    assert(echobean_ble_ctrl_reasm_feed(&r, "{\"cmd\":\"set_config\",\"ssid\":\"abc", 30U, 3000, out_json, sizeof(out_json), &out_len) == 0);
    rc = echobean_ble_ctrl_reasm_feed(&r, "{\"cmd\":\"stop\"}", 14U, 9000, out_json, sizeof(out_json), &out_len);
    assert(rc == 1 && strcmp(out_json, "{\"cmd\":\"stop\"}") == 0);

    /* Overflow reset (>768 bytes rejects and resets cleanly for next command) */
    char huge[800];
    huge[0] = '{';
    memset(huge + 1, 'a', sizeof(huge) - 2);
    huge[sizeof(huge) - 1] = '}';
    assert(echobean_ble_ctrl_reasm_feed(&r, huge, 400U, 10000, out_json, sizeof(out_json), &out_len) == 0);
    assert(echobean_ble_ctrl_reasm_feed(&r, huge + 400, 400U, 10020, out_json, sizeof(out_json), &out_len) == -1);
    rc = echobean_ble_ctrl_reasm_feed(&r, "{\"cmd\":\"status\"}", 16U, 10040, out_json, sizeof(out_json), &out_len);
    assert(rc == 1 && strcmp(out_json, "{\"cmd\":\"status\"}") == 0);

    /* Non-NUL-terminated slice parsing without stack buffer copy */
    const char sliced_cmd[] = "{\"cmd\":\"highlight\"}EXTRA_TRAILING_GARBAGE";
    assert(echobean_ble_parse_control_cmd(sliced_cmd, 19U) == ECHOBEAN_BLE_CMD_HIGHLIGHT);

    /* HTML escaping handles single quotes (e.g. iPhone hotspot SSID "Alice's iPhone") and XSS chars */
    char esc_out[96] = {0};
    echobean_prov_html_escape("Alice's \"Hotspot\" <A&B>", esc_out, sizeof(esc_out));
    assert(strcmp(esc_out, "Alice&#39;s &quot;Hotspot&quot; &lt;A&amp;B&gt;") == 0);
}

int main(void)
{
    test_adc_ladder_continuous_boundaries();
    test_cw2017_math();
    test_ima_adpcm_encode_and_reset();
    test_json_builders_and_parsers();
    test_provisioning_and_ui_helpers();
    test_serial_provisioning_protocol();
    test_multi_wifi_and_endpoint_url_parsing();
    test_offline_flash_store();
    test_ble_audio_relay_protocol();
    test_mac_device_id_and_ble_reassembly();
    printf("ALL FOLOTOY PASSPORT HOST TESTS PASSED\n");
    return 0;
}
