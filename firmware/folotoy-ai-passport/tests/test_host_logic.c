#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../main/bsp_pins.h"
#include "../main/echobean_blufi.h"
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

int main(void)
{
    test_adc_ladder_continuous_boundaries();
    test_cw2017_math();
    test_ima_adpcm_encode_and_reset();
    test_json_builders_and_parsers();
    test_provisioning_and_ui_helpers();
    test_serial_provisioning_protocol();
    printf("ALL FOLOTOY PASSPORT HOST TESTS PASSED\n");
    return 0;
}
