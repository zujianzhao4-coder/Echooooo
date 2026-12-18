#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/event_groups.h"
#include "freertos/task.h"

#include "driver/gpio.h"
#include "driver/i2c_master.h"
#include "esp_adc/adc_cali.h"
#include "esp_adc/adc_cali_scheme.h"
#include "esp_adc/adc_oneshot.h"
#include "esp_attr.h"
#include "esp_err.h"
#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "esp_wifi.h"
#include "nvs_flash.h"

#include "bsp_pins.h"
#include "echobean_ble_audio.h"
#include "echobean_blufi.h"
#include "echobean_offline_store.h"
#include "echobean_provisioning.h"
#include "echobean_streamer.h"
#include "passport_ui.h"

#define ECHOBEAN_FW_VERSION     "1.6.1"
#define SETUP_BOOT_MAGIC        0xE5B00701UL
#define BLE_RELAY_BOOT_MAGIC    0xE5B1E002UL
#define BLE_AUTO_FAILOVER_MAGIC 0xE5B1E003UL
#define BLE_AUTO_WIFI_OFFLINE_MS 90000
#define BLE_AUTO_WIFI_IDLE_MS    180000
#define WIFI_NO_MAC_FAILOVER_OFFLINE_MS 20000
#define WIFI_NO_MAC_FAILOVER_IDLE_MS    60000

#ifndef CONFIG_ECHOBEAN_DEVICE_ID
#define CONFIG_ECHOBEAN_DEVICE_ID ""
#endif
#ifndef CONFIG_ECHOBEAN_CHUNK_SEC
#define CONFIG_ECHOBEAN_CHUNK_SEC 15
#endif

static const char *TAG = "passport_main";

#define WIFI_CONNECTED_BIT    BIT0
#define HOLD_DOWN_SETUP_MS    1200
#define HOLD_UP_MODE_MS       1200
#define AUTO_DIM_IDLE_MS      30000
#define DIM_BRIGHTNESS_PCT    18
#define WIFI_SLOT_TIMEOUT_MS  10000
#define WIFI_FAILOVER_RETRY_MS 25000

static const uint8_t k_brightness_steps[3] = {90, 55, 28};

static EventGroupHandle_t s_wifi_events;
static volatile bool s_wifi_auto_reconnect = false;
static i2c_master_bus_handle_t s_i2c_bus;
static adc_oneshot_unit_handle_t s_adc_handle;
static adc_cali_handle_t s_adc_cali_handle;
static bool s_adc_calibrated;
static RTC_NOINIT_ATTR uint32_t s_boot_mode_magic;

/* BLE Phone Mode async flags (written from NimBLE task, consumed in main loop) */
static volatile bool s_ble_state_dirty = false;
static volatile echobean_ble_ctrl_cmd_t s_pending_ble_cmd = ECHOBEAN_BLE_CMD_UNKNOWN;

/* 2-sample ADC resistor-ladder stability filter (prevents sweep-across glitches) */
static folotoy_key_t s_raw_prev_key = FOLOTOY_KEY_NONE;
static folotoy_key_t s_stable_key = FOLOTOY_KEY_NONE;

static void on_echobean_status(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    int battery_pct,
    const char *status_text,
    void *user_ctx)
{
    (void)user_ctx;
    ESP_LOGI(
        TAG,
        "[LCD] state=%d text=\"%s\" chunks=%lu bat=%d%%",
        (int)state,
        status_text ? status_text : "",
        (unsigned long)committed_chunks,
        battery_pct);

    passport_ui_set_status(state, committed_chunks, battery_pct, status_text);
}

static void on_echobean_transcript(
    uint32_t committed_chunks,
    bool is_highlight,
    const char *transcript,
    void *user_ctx)
{
    (void)user_ctx;
    ESP_LOGI(
        TAG,
        "[SEG #%lu] hl=%d len=%u",
        (unsigned long)committed_chunks,
        is_highlight ? 1 : 0,
        transcript ? (unsigned)strlen(transcript) : 0U);

    passport_ui_set_last_segment(committed_chunks, is_highlight, transcript);
}

static void on_echobean_level(uint8_t level_pct, void *user_ctx)
{
    (void)user_ctx;
    passport_ui_set_audio_level(level_pct);
}

static void init_shared_i2c_bus(void)
{
    if (s_i2c_bus != NULL) {
        return;
    }
    i2c_master_bus_config_t i2c_cfg = {
        .clk_source = I2C_CLK_SRC_DEFAULT,
        .i2c_port = FOLOTOY_I2C_PORT,
        .scl_io_num = FOLOTOY_I2C_SCL_GPIO,
        .sda_io_num = FOLOTOY_I2C_SDA_GPIO,
        .glitch_ignore_cnt = 7,
        .flags.enable_internal_pullup = true,
    };
    esp_err_t err = i2c_new_master_bus(&i2c_cfg, &s_i2c_bus);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "Early I2C0 init failed: %s", esp_err_to_name(err));
        s_i2c_bus = NULL;
    }
}

static int refresh_battery_ui(void)
{
    int pct = -1;
    float vcell_mv = 0.0f;
    if (echobean_cw2017_read_soc(s_i2c_bus, &pct, &vcell_mv) == 0) {
        ESP_LOGI(TAG, "CW2017 SOC: %d%% (%.1f mV)", pct, vcell_mv);
        passport_ui_set_battery(pct);
    }
    return pct;
}

static void on_blufi_state(echobean_blufi_state_t state, const char *detail, void *user_ctx)
{
    (void)user_ctx;
    passport_ui_set_blufi_state(state, detail);
}

static void on_serial_prov_event(echobean_serial_event_t evt, void *user_ctx)
{
    (void)user_ctx;
    if (evt == ECHOBEAN_SERIAL_EVT_PROBED) {
        passport_ui_set_setup_usb_status(false, "Mac Echooooo 已连接", "请在电脑点击一键配对");
    } else if (evt == ECHOBEAN_SERIAL_EVT_SAVED) {
        passport_ui_set_setup_usb_status(true, "Wi-Fi 配置已写入", "正在重启连接网络...");
    }
}

static void init_gpio0_adc_buttons(void)
{
    adc_oneshot_unit_init_cfg_t unit_cfg = {
        .unit_id = ADC_UNIT_1,
        .ulp_mode = ADC_ULP_MODE_DISABLE,
    };
    ESP_ERROR_CHECK(adc_oneshot_new_unit(&unit_cfg, &s_adc_handle));

    adc_oneshot_chan_cfg_t chan_cfg = {
        .atten = ADC_ATTEN_DB_12,
        .bitwidth = ADC_BITWIDTH_DEFAULT,
    };
    ESP_ERROR_CHECK(adc_oneshot_config_channel(s_adc_handle, ADC_CHANNEL_0, &chan_cfg));

    adc_cali_curve_fitting_config_t cali_cfg = {
        .unit_id = ADC_UNIT_1,
        .chan = ADC_CHANNEL_0,
        .atten = ADC_ATTEN_DB_12,
        .bitwidth = ADC_BITWIDTH_DEFAULT,
    };
    if (adc_cali_create_scheme_curve_fitting(&cali_cfg, &s_adc_cali_handle) == ESP_OK) {
        s_adc_calibrated = true;
    }
}

static folotoy_key_t sample_raw_key(void)
{
    int raw = 0;
    if (adc_oneshot_read(s_adc_handle, ADC_CHANNEL_0, &raw) != ESP_OK) {
        return FOLOTOY_KEY_NONE;
    }
    int mv = 0;
    if (s_adc_calibrated && adc_cali_raw_to_voltage(s_adc_cali_handle, raw, &mv) == ESP_OK) {
        return echobean_adc_mv_to_key(mv);
    }
    mv = (raw * 3300) / 4095;
    return echobean_adc_mv_to_key(mv);
}

static folotoy_key_t read_stable_key(void)
{
    folotoy_key_t cur = sample_raw_key();
    if (cur == s_raw_prev_key) {
        s_stable_key = cur;
    }
    s_raw_prev_key = cur;
    return s_stable_key;
}

static void wifi_event_handler(void *arg, esp_event_base_t base, int32_t event_id, void *data)
{
    (void)arg;
    (void)data;
    if (base == WIFI_EVENT && event_id == WIFI_EVENT_STA_START) {
        if (s_wifi_auto_reconnect) {
            (void)esp_wifi_connect();
        }
    } else if (base == WIFI_EVENT && event_id == WIFI_EVENT_STA_DISCONNECTED) {
        xEventGroupClearBits(s_wifi_events, WIFI_CONNECTED_BIT);
        if (s_wifi_auto_reconnect) {
            (void)esp_wifi_connect();
        }
    } else if (base == IP_EVENT && event_id == IP_EVENT_STA_GOT_IP) {
        xEventGroupSetBits(s_wifi_events, WIFI_CONNECTED_BIT);
    }
}

static void init_wifi_sta_driver(void)
{
    s_wifi_events = xEventGroupCreate();
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_netif_create_default_wifi_sta();

    wifi_init_config_t cfg = WIFI_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_wifi_init(&cfg));
    ESP_ERROR_CHECK(esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, &wifi_event_handler, NULL));
    ESP_ERROR_CHECK(esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, &wifi_event_handler, NULL));

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    ESP_ERROR_CHECK(esp_wifi_start());
    ESP_ERROR_CHECK(esp_wifi_set_ps(WIFI_PS_NONE));
}

static void connect_wifi_slot(const char *ssid, const char *pass)
{
    if (!ssid || ssid[0] == '\0') {
        return;
    }
    xEventGroupClearBits(s_wifi_events, WIFI_CONNECTED_BIT);
    (void)esp_wifi_disconnect();

    wifi_config_t wifi_cfg = {0};
    size_t ssid_len = strnlen(ssid, sizeof(wifi_cfg.sta.ssid));
    size_t pass_len = pass ? strnlen(pass, sizeof(wifi_cfg.sta.password)) : 0U;
    memcpy(wifi_cfg.sta.ssid, ssid, ssid_len);
    if (pass_len > 0) {
        memcpy(wifi_cfg.sta.password, pass, pass_len);
    }
    wifi_cfg.sta.threshold.authmode = (pass_len > 0) ? WIFI_AUTH_WPA_WPA2_PSK : WIFI_AUTH_OPEN;

    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_STA, &wifi_cfg));
    (void)esp_wifi_connect();
}

static void on_ble_audio_state(echobean_ble_state_t state, uint16_t mtu, void *user_ctx)
{
    (void)user_ctx;
    ESP_LOGI(TAG, "BLE Audio state=%d mtu=%u", (int)state, (unsigned)mtu);
    s_ble_state_dirty = true;
}

static void on_ble_audio_ctrl(echobean_ble_ctrl_cmd_t cmd, void *user_ctx)
{
    (void)user_ctx;
    if (cmd == ECHOBEAN_BLE_CMD_START || cmd == ECHOBEAN_BLE_CMD_WIFI_MODE) {
        echobean_streamer_request_ble_drain_abort();
    }
    s_pending_ble_cmd = cmd;
}

static void __attribute__((noreturn)) reboot_into_setup_mode(void)
{
    ESP_LOGI(TAG, "Rebooting into effortless Setup Mode (USB + BLUFI)...");
    s_boot_mode_magic = SETUP_BOOT_MAGIC;
    esp_restart();
}

static void __attribute__((noreturn)) reboot_into_ble_mode(uint32_t magic, const char *reason)
{
    ESP_LOGI(TAG, "%s", reason);
    s_boot_mode_magic = magic;
    esp_restart();
}

static void __attribute__((noreturn)) reboot_into_ble_relay_mode(void)
{
    reboot_into_ble_mode(
        BLE_RELAY_BOOT_MAGIC,
        "Rebooting into Outdoor BLE 5.0 Phone Relay Mode (0-PSRAM Wi-Fi-free)...");
}

static void __attribute__((noreturn)) reboot_into_wifi_mode(void)
{
    ESP_LOGI(TAG, "Rebooting into Home/Office Wi-Fi Mode...");
    s_boot_mode_magic = 0;
    esp_restart();
}

static void __attribute__((noreturn)) enter_setup_mode(const echobean_prov_config_t *cfg)
{
    ESP_LOGI(TAG, "Entering effortless Setup Mode (USB + WeChat BLUFI %s)", ECHOBEAN_BLUFI_DEVICE_NAME);
    passport_ui_set_brightness(k_brightness_steps[0]);
    passport_ui_show_setup_easy(ECHOBEAN_BLUFI_DEVICE_NAME);

    bool in_softap_fallback = false;
    if (echobean_blufi_start(cfg, on_blufi_state, NULL) != 0) {
        ESP_LOGW(TAG, "BLUFI start failed, falling back to SoftAP portal");
        echobean_blufi_release_bt_mem();
        passport_ui_show_setup_ap(ECHOBEAN_PROV_AP_SSID, "http://" ECHOBEAN_PROV_AP_IP);
        echobean_prov_start_softap_portal(cfg);
        in_softap_fallback = true;
    }

    /* Wait until user releases any held key on entry */
    while (sample_raw_key() != FOLOTOY_KEY_NONE) {
        vTaskDelay(pdMS_TO_TICKS(40));
    }

    passport_setup_option_t selected = PASSPORT_SETUP_OPT_USB;
    folotoy_key_t prev_key = FOLOTOY_KEY_NONE;
    int64_t last_key_ms = 0;
    int64_t last_bat_ms = esp_timer_get_time() / 1000LL;

    while (true) {
        int64_t now_ms = esp_timer_get_time() / 1000LL;
        if ((now_ms - last_bat_ms) >= 30000) {
            last_bat_ms = now_ms;
            (void)refresh_battery_ui();
        }

        folotoy_key_t key = read_stable_key();
        if (key != FOLOTOY_KEY_NONE && prev_key == FOLOTOY_KEY_NONE && (now_ms - last_key_ms) >= 220) {
            last_key_ms = now_ms;
            if (!in_softap_fallback) {
                if (key == FOLOTOY_KEY_UP) {
                    selected = (passport_setup_option_t)(((int)selected + 3) % 4);
                    passport_ui_set_setup_selection(selected);
                } else if (key == FOLOTOY_KEY_DOWN) {
                    selected = (passport_setup_option_t)(((int)selected + 1) % 4);
                    passport_ui_set_setup_selection(selected);
                } else if (key == FOLOTOY_KEY_OK) {
                    if (selected == PASSPORT_SETUP_OPT_USB) {
                        passport_ui_set_setup_usb_status(
                            false,
                            "USB 串口已就绪",
                            "打开 Mac Echooooo 自动弹窗");
                    } else if (selected == PASSPORT_SETUP_OPT_BLUFI) {
                        passport_ui_set_setup_usb_status(
                            false,
                            "蓝牙广播: BLUFI_FoloPassport",
                            "微信搜: 蓝牙配网-FoloToy");
                    } else if (selected == PASSPORT_SETUP_OPT_SOFTAP) {
                        ESP_LOGI(TAG, "OK on SoftAP option -> switching to SoftAP portal");
                        echobean_blufi_stop();
                        echobean_blufi_release_bt_mem();
                        passport_ui_show_setup_ap(ECHOBEAN_PROV_AP_SSID, "http://" ECHOBEAN_PROV_AP_IP);
                        echobean_prov_start_softap_portal(cfg);
                        in_softap_fallback = true;
                    } else {
                        ESP_LOGI(TAG, "OK on BLE Phone Mode -> rebooting into Outdoor BLE Relay Mode");
                        passport_ui_set_setup_usb_status(
                            false,
                            "切换蓝牙手机模式...",
                            "正在重启连接 iPhone");
                        echobean_blufi_stop();
                        vTaskDelay(pdMS_TO_TICKS(250));
                        reboot_into_ble_relay_mode();
                    }
                }
            } else {
                if (key == FOLOTOY_KEY_OK || key == FOLOTOY_KEY_DOWN) {
                    ESP_LOGI(TAG, "Key in SoftAP fallback -> rebooting back to setup");
                    reboot_into_setup_mode();
                }
            }
        }
        prev_key = key;
        vTaskDelay(pdMS_TO_TICKS(30));
    }
}

static bool apply_json_field_if_present(
    const char *json,
    const char *key,
    char *dst,
    size_t dst_size)
{
    if (!json || !key || !dst || dst_size == 0) {
        return false;
    }
    char buf[96];
    size_t cap = (dst_size <= sizeof(buf)) ? dst_size : sizeof(buf);
    if (!echobean_prov_parse_json_string(json, key, buf, cap)) {
        return false;
    }
    memcpy(dst, buf, cap);
    dst[dst_size - 1U] = '\0';
    return true;
}

static void apply_ble_remote_config(echobean_prov_config_t *prov_cfg, const char *cfg_json)
{
    if (!prov_cfg || !cfg_json || cfg_json[0] == '\0') {
        return;
    }
    echobean_prov_config_t next_cfg = *prov_cfg;
    if (apply_json_field_if_present(cfg_json, "ssid", next_cfg.wifi_ssid, sizeof(next_cfg.wifi_ssid))) {
        if (!apply_json_field_if_present(cfg_json, "pass", next_cfg.wifi_pass, sizeof(next_cfg.wifi_pass)) &&
            (strstr(cfg_json, "\"pass\":\"\"") != NULL || strstr(cfg_json, "\"pass\": \"\"") != NULL)) {
            next_cfg.wifi_pass[0] = '\0';
        }
    }
    (void)apply_json_field_if_present(cfg_json, "ssid1", next_cfg.wifi_backup_ssid[0], sizeof(next_cfg.wifi_backup_ssid[0]));
    (void)apply_json_field_if_present(cfg_json, "pass1", next_cfg.wifi_backup_pass[0], sizeof(next_cfg.wifi_backup_pass[0]));
    (void)apply_json_field_if_present(cfg_json, "ssid2", next_cfg.wifi_backup_ssid[1], sizeof(next_cfg.wifi_backup_ssid[1]));
    (void)apply_json_field_if_present(cfg_json, "pass2", next_cfg.wifi_backup_pass[1], sizeof(next_cfg.wifi_backup_pass[1]));
    (void)apply_json_field_if_present(cfg_json, "host", next_cfg.server_host, sizeof(next_cfg.server_host));
    uint16_t port = 0;
    if (echobean_prov_parse_json_uint16(cfg_json, "port", &port) && port > 0) {
        next_cfg.server_port = port;
    }
    (void)apply_json_field_if_present(cfg_json, "token", next_cfg.pairing_token, sizeof(next_cfg.pairing_token));
    (void)apply_json_field_if_present(cfg_json, "name", next_cfg.device_name, sizeof(next_cfg.device_name));
    char parsed_dev_id[48] = {0};
    if (echobean_prov_parse_json_string(cfg_json, "device_id", parsed_dev_id, sizeof(parsed_dev_id))) {
        if (!echobean_prov_device_id_is_placeholder(parsed_dev_id)) {
            snprintf(next_cfg.device_id, sizeof(next_cfg.device_id), "%s", parsed_dev_id);
        } else {
            echobean_prov_default_device_id(next_cfg.device_id, sizeof(next_cfg.device_id));
        }
    } else if (echobean_prov_device_id_is_placeholder(next_cfg.device_id)) {
        echobean_prov_default_device_id(next_cfg.device_id, sizeof(next_cfg.device_id));
    }
    if (echobean_prov_save_config(&next_cfg) == 0) {
        *prov_cfg = next_cfg;
        echobean_prov_update_serial_identity(prov_cfg->device_id, prov_cfg);
        ESP_LOGI(TAG, "Saved BLE wireless config: id=%s ssid=%s host=%s:%u",
                 prov_cfg->device_id, prov_cfg->wifi_ssid, prov_cfg->server_host, (unsigned)prov_cfg->server_port);
        passport_ui_show_toast("Wi-Fi 已保存", 0x2DD4BF, 2000);
    } else {
        passport_ui_show_toast("保存失败", 0xEF4444, 1800);
    }
}

static void __attribute__((noreturn)) enter_ble_relay_mode(
    echobean_prov_config_t *prov_cfg,
    bool offline_store_ok,
    int boot_battery_pct,
    bool auto_failover)
{
    ESP_LOGI(TAG, "Entering Outdoor BLE 5.0 Phone Relay Mode (v%s, Wi-Fi disabled, auto_failover=%d, 0 PSRAM)",
             ECHOBEAN_FW_VERSION, auto_failover ? 1 : 0);

    echobean_streamer_config_t streamer_cfg = {
        .host = "ble",
        .port = 0,
        .use_tls = false,
        .device_id = (prov_cfg && prov_cfg->device_id[0] != '\0') ? prov_cfg->device_id : "folotoy-passport-01",
        .device_name = prov_cfg ? prov_cfg->device_name : "FoloToy AI Passport",
        .firmware_version = ECHOBEAN_FW_VERSION,
        .auth_token = NULL,
        .chunk_sec = (uint16_t)CONFIG_ECHOBEAN_CHUNK_SEC,
        .use_adpcm = true,
        .ble_only_mode = true,
        .init_audio_hw = true,
        .shared_i2c_bus = s_i2c_bus,
        .status_cb = on_echobean_status,
        .status_user_ctx = NULL,
        .transcript_cb = on_echobean_transcript,
        .transcript_user_ctx = NULL,
        .level_cb = on_echobean_level,
        .level_user_ctx = NULL,
    };

    if (echobean_streamer_init(&streamer_cfg) != 0) {
        ESP_LOGE(TAG, "BLE Phone Mode: failed to initialize audio streamer");
        reboot_into_wifi_mode();
    }

    int battery_pct = (boot_battery_pct >= 0) ? boot_battery_pct : 100;
    int fresh_bat = refresh_battery_ui();
    if (fresh_bat >= 0) {
        battery_pct = fresh_bat;
    }

    size_t offline_pending = offline_store_ok ? echobean_offline_pending_count() : 0U;
    s_ble_state_dirty = false;
    s_pending_ble_cmd = ECHOBEAN_BLE_CMD_UNKNOWN;

    passport_ui_set_ble_mode(true, false, false);
    passport_ui_set_offline_pending(offline_pending);
    passport_ui_set_status(ECHOBEAN_STATE_IDLE, 0, battery_pct, "BLE Idle");

    if (echobean_ble_audio_start(ECHOBEAN_FW_VERSION, on_ble_audio_state, on_ble_audio_ctrl, NULL) != 0) {
        ESP_LOGE(TAG, "Failed to start BLE Audio GATT server -> falling back to offline mode");
        passport_ui_show_toast("蓝牙启动失败 · 可离线录音", 0xEF4444, 2400);
    } else {
        (void)echobean_ble_audio_update_telemetry(battery_pct, false, offline_pending);
    }

    /* Wait until user releases any held key on mode entry */
    while (sample_raw_key() != FOLOTOY_KEY_NONE) {
        vTaskDelay(pdMS_TO_TICKS(30));
    }

    folotoy_key_t prev_key = FOLOTOY_KEY_NONE;
    int64_t down_hold_start_ms = -1;
    int64_t up_hold_start_ms = -1;
    int64_t last_key_ms = 0;
    int64_t last_activity_ms = esp_timer_get_time() / 1000LL;
    int64_t last_bat_ms = last_activity_ms;
    int64_t last_drain_ms = last_activity_ms;
    int64_t drain_backoff_ms = 1200;
    int64_t sub_start_ms = 0;
    int64_t unconnected_since_ms = last_activity_ms;
    int64_t rec_start_ms = 0;
    int64_t last_rec_tick_ms = 0;
    uint8_t brightness_idx = 0;
    bool is_dimmed = false;
    bool was_subscribed = false;

    ESP_LOGI(TAG, "BLE Phone Mode ready. OK=BLE/Offline Rec, UP=Highlight/Hold-WiFi, DN=Flush/Hold-Setup.");

    while (true) {
        int64_t now_ms = esp_timer_get_time() / 1000LL;

        /* 1. Sync BLE connection / subscription UI transitions */
        if (s_ble_state_dirty) {
            s_ble_state_dirty = false;
            bool conn = echobean_ble_audio_is_connected();
            bool sub = echobean_ble_audio_is_subscribed();
            passport_ui_set_ble_mode(true, conn, sub);
            if (conn) {
                unconnected_since_ms = now_ms;
            }
            if (sub && !was_subscribed) {
                passport_ui_show_toast("蓝牙已连 · 实时同步", 0x3B82F6, 1800);
                drain_backoff_ms = 1200;
                last_drain_ms = now_ms;
                sub_start_ms = now_ms;
                (void)echobean_ble_audio_update_telemetry(
                    battery_pct,
                    echobean_streamer_is_recording(),
                    offline_pending);
            } else if (!conn && was_subscribed) {
                passport_ui_show_toast("等待蓝牙连接", 0xF59E0B, 1800);
                sub_start_ms = 0;
            }
            was_subscribed = sub;
        }

        /* 1b. Apply any wireless Wi-Fi / Mac endpoint configuration written over BLE */
        char ble_cfg_json[ECHOBEAN_BLE_CTRL_MAX_PAYLOAD_BYTES + 1U];
        if (echobean_ble_audio_consume_pending_config_json(ble_cfg_json, sizeof(ble_cfg_json))) {
            last_activity_ms = now_ms;
            if (is_dimmed) {
                is_dimmed = false;
                passport_ui_set_brightness(k_brightness_steps[brightness_idx]);
            }
            apply_ble_remote_config(prov_cfg, ble_cfg_json);
            if ((strstr(ble_cfg_json, "\"reboot_wifi\":true") != NULL ||
                 strstr(ble_cfg_json, "\"reboot_wifi\": true") != NULL) &&
                !echobean_streamer_is_recording() &&
                echobean_prov_has_wifi_creds(prov_cfg)) {
                vTaskDelay(pdMS_TO_TICKS(350));
                echobean_streamer_deinit();
                echobean_ble_audio_stop();
                reboot_into_wifi_mode();
            }
        }

        /* 2. Execute remote control command written by iPhone or Mac */
        echobean_ble_ctrl_cmd_t cmd = s_pending_ble_cmd;
        if (cmd != ECHOBEAN_BLE_CMD_UNKNOWN) {
            s_pending_ble_cmd = ECHOBEAN_BLE_CMD_UNKNOWN;
            last_activity_ms = now_ms;
            if (is_dimmed) {
                is_dimmed = false;
                passport_ui_set_brightness(k_brightness_steps[brightness_idx]);
            }
            switch (cmd) {
            case ECHOBEAN_BLE_CMD_START:
                if (!echobean_streamer_is_recording() && echobean_ble_audio_is_subscribed()) {
                    rec_start_ms = now_ms;
                    last_rec_tick_ms = now_ms;
                    passport_ui_set_recording_elapsed(0);
                    if (echobean_streamer_start_ble_relay() == 0) {
                        passport_ui_show_toast("蓝牙已连 · 实时同步", 0x3B82F6, 1800);
                        (void)echobean_ble_audio_update_telemetry(battery_pct, true, offline_pending);
                    }
                }
                break;
            case ECHOBEAN_BLE_CMD_STOP:
                if (echobean_streamer_is_recording()) {
                    bool was_off = echobean_streamer_is_offline_recording();
                    echobean_streamer_stop();
                    if (was_off && offline_store_ok) {
                        offline_pending = echobean_offline_pending_count();
                        passport_ui_set_offline_pending(offline_pending);
                    }
                    (void)echobean_ble_audio_update_telemetry(battery_pct, false, offline_pending);
                }
                break;
            case ECHOBEAN_BLE_CMD_HIGHLIGHT:
                if (echobean_streamer_is_recording() &&
                    echobean_streamer_send_highlight("iphone_cmd") == 0) {
                    passport_ui_flash_highlight();
                }
                break;
            case ECHOBEAN_BLE_CMD_STATUS: {
                int fresh = refresh_battery_ui();
                if (fresh >= 0) {
                    battery_pct = fresh;
                }
                if (offline_store_ok) {
                    offline_pending = echobean_offline_pending_count();
                }
                (void)echobean_ble_audio_update_telemetry(
                    battery_pct,
                    echobean_streamer_is_recording(),
                    offline_pending);
                break;
            }
            case ECHOBEAN_BLE_CMD_WIFI_MODE:
                if (!echobean_streamer_is_recording()) {
                    passport_ui_show_toast("切换 Wi-Fi 模式...", 0x2DD4BF, 800);
                    vTaskDelay(pdMS_TO_TICKS(250));
                    echobean_streamer_deinit();
                    echobean_ble_audio_stop();
                    reboot_into_wifi_mode();
                }
                break;
            case ECHOBEAN_BLE_CMD_DRAIN:
                drain_backoff_ms = 0;
                last_drain_ms = 0;
                break;
            default:
                break;
            }
        }

        /* 3. Physical 3-key input */
        folotoy_key_t key = read_stable_key();
        if (key != FOLOTOY_KEY_NONE) {
            last_activity_ms = now_ms;
            if (is_dimmed) {
                is_dimmed = false;
                passport_ui_set_brightness(k_brightness_steps[brightness_idx]);
            }
        }

        /* Hold DOWN > 1.2s while idle -> Setup Mode */
        if (key == FOLOTOY_KEY_DOWN && !echobean_streamer_is_recording()) {
            if (down_hold_start_ms < 0) {
                down_hold_start_ms = now_ms;
            } else if ((now_ms - down_hold_start_ms) >= HOLD_DOWN_SETUP_MS) {
                echobean_streamer_deinit();
                echobean_ble_audio_stop();
                reboot_into_setup_mode();
            }
        } else {
            down_hold_start_ms = -1;
        }

        /* Hold UP > 1.2s while idle -> reboot back to Wi-Fi Mode; short tap UP -> brightness */
        if (key == FOLOTOY_KEY_UP && !echobean_streamer_is_recording()) {
            if (up_hold_start_ms < 0) {
                up_hold_start_ms = now_ms;
            } else if ((now_ms - up_hold_start_ms) >= HOLD_UP_MODE_MS) {
                passport_ui_show_toast("切换 Wi-Fi 模式...", 0x2DD4BF, 800);
                vTaskDelay(pdMS_TO_TICKS(250));
                echobean_streamer_deinit();
                echobean_ble_audio_stop();
                reboot_into_wifi_mode();
            }
        } else {
            if (prev_key == FOLOTOY_KEY_UP && up_hold_start_ms >= 0 &&
                !echobean_streamer_is_recording() &&
                (now_ms - up_hold_start_ms) < HOLD_UP_MODE_MS &&
                (now_ms - last_key_ms) >= 180) {
                last_key_ms = now_ms;
                brightness_idx = (uint8_t)((brightness_idx + 1U) % 3U);
                passport_ui_set_brightness(k_brightness_steps[brightness_idx]);
                char bmsg[32];
                snprintf(bmsg, sizeof(bmsg), "亮度: %u%%", (unsigned)k_brightness_steps[brightness_idx]);
                passport_ui_show_toast(bmsg, 0x2DD4BF, 1400);
            }
            up_hold_start_ms = -1;
        }

        if (key != FOLOTOY_KEY_NONE && prev_key == FOLOTOY_KEY_NONE && (now_ms - last_key_ms) >= 240) {
            last_key_ms = now_ms;
            switch (key) {
            case FOLOTOY_KEY_OK:
                if (echobean_streamer_is_recording()) {
                    bool was_off = echobean_streamer_is_offline_recording();
                    ESP_LOGI(TAG, "Key OK -> stopping %s recording", was_off ? "offline" : "BLE");
                    echobean_streamer_stop();
                    if (was_off && offline_store_ok) {
                        offline_pending = echobean_offline_pending_count();
                        passport_ui_set_offline_pending(offline_pending);
                        char omsg[64];
                        snprintf(omsg, sizeof(omsg), "已存闪存 · 离线待传 %u 段", (unsigned)offline_pending);
                        passport_ui_show_toast(omsg, 0xF59E0B, 2200);
                        drain_backoff_ms = 1200;
                        last_drain_ms = now_ms;
                    } else {
                        passport_ui_show_toast("已提交本段至 iPhone", 0x3B82F6, 1800);
                    }
                    (void)echobean_ble_audio_update_telemetry(battery_pct, false, offline_pending);
                } else {
                    rec_start_ms = now_ms;
                    last_rec_tick_ms = now_ms;
                    passport_ui_set_recording_elapsed(0);

                    if (echobean_ble_audio_is_subscribed() && echobean_streamer_start_ble_relay() == 0) {
                        passport_ui_show_toast("蓝牙已连 · 实时同步", 0x3B82F6, 1800);
                        (void)echobean_ble_audio_update_telemetry(battery_pct, true, offline_pending);
                    } else if (offline_store_ok && echobean_streamer_start_offline() == 0) {
                        passport_ui_show_toast("离线录音中 · 存入闪存", 0xF59E0B, 1800);
                        (void)echobean_ble_audio_update_telemetry(battery_pct, true, offline_pending);
                    } else {
                        passport_ui_show_toast("等待蓝牙连接", 0xEF4444, 1800);
                    }
                }
                break;
            case FOLOTOY_KEY_UP:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key UP -> BLE/Offline highlight");
                    if (echobean_streamer_send_highlight("passport_up_key") == 0) {
                        passport_ui_flash_highlight();
                    }
                }
                break;
            case FOLOTOY_KEY_DOWN:
                if (echobean_streamer_is_recording()) {
                    bool is_off = echobean_streamer_is_offline_recording();
                    echobean_streamer_send_flush();
                    if (is_off && offline_store_ok) {
                        passport_ui_show_toast("已分段存入闪存", 0xF59E0B, 1500);
                    } else {
                        passport_ui_show_toast("已提交本段", 0x3B82F6, 1500);
                    }
                } else {
                    passport_ui_show_toast("长按 UP 切 Wi-Fi · DN 配网", 0x94A3B8, 1400);
                }
                break;
            default:
                break;
            }
        }
        prev_key = key;

        /* 4. Live recording timer & idle auto-dim */
        if (echobean_streamer_is_recording()) {
            last_activity_ms = now_ms;
            if ((now_ms - last_rec_tick_ms) >= 1000) {
                last_rec_tick_ms = now_ms;
                passport_ui_set_recording_elapsed((uint32_t)((now_ms - rec_start_ms) / 1000LL));
                if (offline_store_ok && echobean_streamer_is_offline_recording()) {
                    size_t cur_pending = echobean_offline_pending_count();
                    if (cur_pending != offline_pending) {
                        offline_pending = cur_pending;
                        passport_ui_set_offline_pending(offline_pending);
                    }
                }
            }
        } else if (!is_dimmed && (now_ms - last_activity_ms) >= AUTO_DIM_IDLE_MS) {
            is_dimmed = true;
            passport_ui_set_brightness(DIM_BRIGHTNESS_PCT);
        }

        passport_ui_tick(now_ms);

        /* Sync UI counter if USB serial drained an offline slot in background */
        if (offline_store_ok && !echobean_streamer_is_recording()) {
            size_t cur_pending = echobean_offline_pending_count();
            if (cur_pending != offline_pending) {
                offline_pending = cur_pending;
                passport_ui_set_offline_pending(offline_pending);
                (void)echobean_ble_audio_update_telemetry(battery_pct, false, offline_pending);
            }
        }

        if (echobean_ble_audio_is_connected() || echobean_streamer_is_recording()) {
            unconnected_since_ms = now_ms;
        }

        /* 5. Drain pending 5MB Flash offline slots to iPhone over BLE when idle & MTU ready */
        if (offline_store_ok && echobean_ble_audio_is_subscribed() &&
            !echobean_streamer_is_recording() &&
            !echobean_offline_is_usb_sync_busy(4000) &&
            echobean_offline_pending_count() > 0 &&
            (echobean_ble_audio_get_mtu() > 23 || (sub_start_ms > 0 && (now_ms - sub_start_ms) >= 1500)) &&
            (now_ms - last_drain_ms) >= drain_backoff_ms) {
            last_drain_ms = now_ms;
            passport_ui_set_status(
                ECHOBEAN_STATE_SYNCING,
                echobean_streamer_get_committed_count(),
                battery_pct,
                "BLE Sync");
            passport_ui_show_toast("正在蓝牙同步...", 0x6366F1, 4000);

            int drc = echobean_streamer_drain_offline_slot_ble();
            offline_pending = echobean_offline_pending_count();
            passport_ui_set_offline_pending(offline_pending);
            passport_ui_set_status(
                ECHOBEAN_STATE_IDLE,
                echobean_streamer_get_committed_count(),
                battery_pct,
                "BLE Idle");
            (void)echobean_ble_audio_update_telemetry(battery_pct, false, offline_pending);

            if (drc == 0) {
                drain_backoff_ms = 500;
                if (offline_pending == 0) {
                    passport_ui_show_toast("离线录音已全部同步", 0x2DD4BF, 2400);
                } else {
                    char dmsg[64];
                    snprintf(dmsg, sizeof(dmsg), "已传 1 段 · 离线待传 %u 段", (unsigned)offline_pending);
                    passport_ui_show_toast(dmsg, 0x3B82F6, 2000);
                }
            } else if (drc < 0) {
                drain_backoff_ms = 5000;
            }
        }

        /* 6. Auto-Failover Recovery: retry Wi-Fi periodically when idle without iPhone BLE */
        if (auto_failover &&
            echobean_prov_has_wifi_creds(prov_cfg) &&
            !echobean_ble_audio_is_connected() &&
            !echobean_streamer_is_recording() &&
            !echobean_offline_is_usb_sync_busy(4000)) {
            int64_t recovery_ms = (offline_pending > 0) ? BLE_AUTO_WIFI_OFFLINE_MS : BLE_AUTO_WIFI_IDLE_MS;
            if ((now_ms - unconnected_since_ms) >= recovery_ms) {
                ESP_LOGI(TAG, "Auto-failover BLE idle timeout (%lld ms, pending=%u) -> retrying Wi-Fi Mode",
                         (long long)(now_ms - unconnected_since_ms), (unsigned)offline_pending);
                passport_ui_show_toast("重连 Wi-Fi 同步...", 0x3B82F6, 800);
                echobean_streamer_deinit();
                echobean_ble_audio_stop();
                vTaskDelay(pdMS_TO_TICKS(200));
                reboot_into_wifi_mode();
            }
        }

        /* 7. Periodic 30s CW2017 battery refresh + BLE Telemetry notification */
        if ((now_ms - last_bat_ms) >= 30000) {
            last_bat_ms = now_ms;
            int fresh = refresh_battery_ui();
            if (fresh >= 0) {
                battery_pct = fresh;
            }
            (void)echobean_ble_audio_update_telemetry(
                battery_pct,
                echobean_streamer_is_recording(),
                offline_pending);
        }

        vTaskDelay(pdMS_TO_TICKS(25));
    }
}

void app_main(void)
{
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ESP_ERROR_CHECK(nvs_flash_init());
    }

    esp_reset_reason_t rst_reason = esp_reset_reason();
    bool requested_setup = (rst_reason == ESP_RST_SW && s_boot_mode_magic == SETUP_BOOT_MAGIC);
    bool requested_ble_manual = (rst_reason == ESP_RST_SW && s_boot_mode_magic == BLE_RELAY_BOOT_MAGIC);
    bool requested_ble_auto = (rst_reason == ESP_RST_SW && s_boot_mode_magic == BLE_AUTO_FAILOVER_MAGIC);
    bool requested_ble_relay = requested_ble_manual || requested_ble_auto;
    s_boot_mode_magic = 0;

    init_gpio0_adc_buttons();
    init_shared_i2c_bus();
    passport_ui_init();

    /* Immediately display real CW2017 battery % on first screen (even in Setup / BLE Mode) */
    int boot_battery_pct = refresh_battery_ui();

    /* Initialize 5MB internal flash offline recording cache */
    bool offline_store_ok = (echobean_offline_init() == ECHOBEAN_OFFLINE_OK);
    size_t offline_pending = offline_store_ok ? echobean_offline_pending_count() : 0U;
    passport_ui_set_offline_pending(offline_pending);

    echobean_prov_config_t prov_cfg;
    echobean_prov_load_config(&prov_cfg);
    ESP_LOGI(TAG, "FoloToy AI Passport v%s (device_id=%s)", ECHOBEAN_FW_VERSION, prov_cfg.device_id);

    /* Start USB-Serial/JTAG provisioning listener early so 1-click Mac setup always works */
    echobean_prov_set_serial_event_cb(on_serial_prov_event, NULL);
    echobean_prov_start_serial_listener(prov_cfg.device_id, ECHOBEAN_FW_VERSION, &prov_cfg);

    if (requested_setup || sample_raw_key() == FOLOTOY_KEY_DOWN) {
        enter_setup_mode(&prov_cfg);
    }

    if (requested_ble_relay) {
        /* Mode 2: Outdoor BLE 5.0 Phone Relay Mode (Wi-Fi never initialized, 100% 0-PSRAM safe) */
        enter_ble_relay_mode(&prov_cfg, offline_store_ok, boot_battery_pct, requested_ble_auto);
    }

    if (!echobean_prov_has_wifi_creds(&prov_cfg)) {
        enter_setup_mode(&prov_cfg);
    }

    /* Normal boot: free BLE controller + host SRAM (~40KB) before Wi-Fi/WS/Audio */
    echobean_blufi_release_bt_mem();

    const char *slot_ssids[ECHOBEAN_PROV_MAX_WIFI_SLOTS] = {0};
    const char *slot_passes[ECHOBEAN_PROV_MAX_WIFI_SLOTS] = {0};
    size_t wifi_slot_count = echobean_prov_get_wifi_slots(&prov_cfg, slot_ssids, slot_passes);
    size_t active_slot_idx = 0;

    init_wifi_sta_driver();

    bool wifi_connected = false;
    bool quick_start_offline = false;
    int64_t down_hold_start_ms = -1;
    folotoy_key_t boot_prev_key = FOLOTOY_KEY_NONE;

    for (size_t s = 0; s < wifi_slot_count && !wifi_connected && !quick_start_offline; ++s) {
        active_slot_idx = s;
        ESP_LOGI(TAG, "Connecting Wi-Fi slot %u/%u (%s)...",
                 (unsigned)(s + 1), (unsigned)wifi_slot_count, slot_ssids[s]);
        passport_ui_set_network(slot_ssids[s], NULL, prov_cfg.server_port, false);
        s_wifi_auto_reconnect = false;
        connect_wifi_slot(slot_ssids[s], slot_passes[s]);

        int64_t slot_start_ms = esp_timer_get_time() / 1000LL;
        while ((esp_timer_get_time() / 1000LL - slot_start_ms) < WIFI_SLOT_TIMEOUT_MS) {
            EventBits_t bits = xEventGroupWaitBits(
                s_wifi_events,
                WIFI_CONNECTED_BIT,
                pdFALSE,
                pdTRUE,
                pdMS_TO_TICKS(30));
            if ((bits & WIFI_CONNECTED_BIT) != 0) {
                wifi_connected = true;
                s_wifi_auto_reconnect = true;
                break;
            }
            int64_t now_ms = esp_timer_get_time() / 1000LL;
            folotoy_key_t key = read_stable_key();
            if (key == FOLOTOY_KEY_DOWN) {
                if (down_hold_start_ms < 0) {
                    down_hold_start_ms = now_ms;
                } else if ((now_ms - down_hold_start_ms) >= HOLD_DOWN_SETUP_MS) {
                    reboot_into_setup_mode();
                }
            } else {
                down_hold_start_ms = -1;
            }
            if (key == FOLOTOY_KEY_OK && boot_prev_key == FOLOTOY_KEY_NONE) {
                ESP_LOGI(TAG, "OK pressed during Wi-Fi boot -> entering Offline Recording Mode");
                quick_start_offline = true;
                break;
            }
            boot_prev_key = key;
        }
    }

    /* Automatic Outdoor Failover: all configured Wi-Fi SSIDs unreachable -> clean reboot into BLE Phone Mode */
    if (!wifi_connected && !quick_start_offline) {
        ESP_LOGW(TAG, "All Wi-Fi slots failed during boot -> switching to Outdoor BLE Phone Mode");
        passport_ui_show_toast("未连 Wi-Fi · 切换手机蓝牙", 0x3B82F6, 1200);
        (void)esp_wifi_disconnect();
        (void)esp_wifi_stop();
        (void)esp_wifi_deinit();
        vTaskDelay(pdMS_TO_TICKS(350));
        reboot_into_ble_mode(
            BLE_AUTO_FAILOVER_MAGIC,
            "Auto-failover to Outdoor BLE 5.0 Phone Relay Mode (will re-check Wi-Fi when idle)...");
    }

    char resolved_host[96] = {0};
    uint16_t resolved_port = prov_cfg.server_port ? prov_cfg.server_port : ECHOBEAN_PROV_DEFAULT_PORT;
    bool resolved_tls = false;
    bool auto_mdns = false;
    bool endpoint_resolved = false;

    if (echobean_prov_parse_endpoint_url(
            prov_cfg.server_host,
            prov_cfg.server_port,
            resolved_host,
            sizeof(resolved_host),
            &resolved_port,
            &resolved_tls)) {
        auto_mdns = false;
        endpoint_resolved = true;
    } else {
        auto_mdns = true;
        resolved_tls = false;
        if (wifi_connected) {
            passport_ui_set_network(slot_ssids[active_slot_idx], NULL, resolved_port, true);
            if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 2500) == 0) {
                endpoint_resolved = true;
            }
        }
    }

    echobean_streamer_config_t streamer_cfg = {
        .host = endpoint_resolved ? resolved_host : "auto",
        .port = resolved_port,
        .use_tls = resolved_tls,
        .device_id = prov_cfg.device_id,
        .device_name = prov_cfg.device_name,
        .firmware_version = ECHOBEAN_FW_VERSION,
        .auth_token = prov_cfg.pairing_token,
        .chunk_sec = (uint16_t)CONFIG_ECHOBEAN_CHUNK_SEC,
        .use_adpcm = true,
        .init_audio_hw = true,
        .shared_i2c_bus = s_i2c_bus,
        .status_cb = on_echobean_status,
        .status_user_ctx = NULL,
        .transcript_cb = on_echobean_transcript,
        .transcript_user_ctx = NULL,
        .level_cb = on_echobean_level,
        .level_user_ctx = NULL,
    };

    if (echobean_streamer_init(&streamer_cfg) != 0) {
        ESP_LOGE(TAG, "Failed to initialize Echooooo streamer");
        return;
    }

    int battery_pct = (boot_battery_pct >= 0) ? boot_battery_pct : 100;
    int fresh_bat = refresh_battery_ui();
    if (fresh_bat >= 0) {
        battery_pct = fresh_bat;
    }

    bool registered = false;
    uint8_t consecutive_server_failures = 0;
    if (wifi_connected && endpoint_resolved) {
        passport_ui_set_network(slot_ssids[active_slot_idx], resolved_host, resolved_port, false);
        if (echobean_streamer_register_device(battery_pct) == 0) {
            registered = true;
            consecutive_server_failures = 0;
        } else {
            consecutive_server_failures = 1;
            if (!auto_mdns) {
                ESP_LOGW(TAG, "Configured server unreachable at boot -> probing mDNS fallback");
                if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 1500) == 0) {
                    auto_mdns = true;
                    resolved_tls = false;
                    endpoint_resolved = true;
                    echobean_streamer_update_endpoint_ex(resolved_host, resolved_port, false, NULL);
                    passport_ui_set_network(slot_ssids[active_slot_idx], resolved_host, resolved_port, false);
                    if (echobean_streamer_register_device(battery_pct) == 0) {
                        registered = true;
                        consecutive_server_failures = 0;
                    }
                }
            }
        }
    } else if (wifi_connected) {
        passport_ui_set_network(slot_ssids[active_slot_idx], NULL, resolved_port, true);
    } else {
        ESP_LOGW(TAG, "All Wi-Fi slots unavailable -> ready in Offline Recording Mode");
        passport_ui_set_network(NULL, NULL, resolved_port, false);
    }
    passport_ui_set_offline_pending(offline_pending);
    passport_ui_set_status(ECHOBEAN_STATE_IDLE, 0, battery_pct, "Idle");

    folotoy_key_t prev_key = FOLOTOY_KEY_NONE;
    down_hold_start_ms = -1;
    int64_t up_hold_start_ms = -1;
    int64_t last_key_ms = 0;
    int64_t last_activity_ms = esp_timer_get_time() / 1000LL;
    int64_t last_heartbeat_ms = last_activity_ms;
    int64_t last_mdns_retry_ms = last_activity_ms;
    int64_t last_wifi_retry_ms = last_activity_ms;
    int64_t last_drain_ms = last_activity_ms;
    int64_t mac_unreachable_since_ms = last_activity_ms;
    int64_t drain_backoff_ms = 1200;
    int64_t rec_start_ms = 0;
    int64_t last_rec_tick_ms = 0;
    uint8_t brightness_idx = 0;
    bool is_dimmed = false;

    if (quick_start_offline && offline_store_ok) {
        rec_start_ms = last_activity_ms;
        last_rec_tick_ms = last_activity_ms;
        passport_ui_set_recording_elapsed(0);
        if (echobean_streamer_start_offline() == 0) {
            passport_ui_show_toast("离线录音中 · 存入闪存", 0xF59E0B, 1800);
        }
    }

    ESP_LOGI(TAG, "Ready (v%s). OK=Rec/Stop (auto-offline), UP=Highlight/Brightness, DOWN=Flush/Hold-Setup.",
             ECHOBEAN_FW_VERSION);

    while (true) {
        int64_t now_ms = esp_timer_get_time() / 1000LL;
        bool now_wifi = ((xEventGroupGetBits(s_wifi_events) & WIFI_CONNECTED_BIT) != 0);

        /* Handle Wi-Fi link state transitions cleanly */
        if (now_wifi && !wifi_connected) {
            wifi_connected = true;
            s_wifi_auto_reconnect = true;
            ESP_LOGI(TAG, "Wi-Fi connected on slot %u (%s)",
                     (unsigned)(active_slot_idx + 1), slot_ssids[active_slot_idx]);
            if (auto_mdns && !endpoint_resolved) {
                passport_ui_set_network(slot_ssids[active_slot_idx], NULL, resolved_port, true);
                if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 1500) == 0) {
                    endpoint_resolved = true;
                    resolved_tls = false;
                    echobean_streamer_update_endpoint_ex(resolved_host, resolved_port, false, NULL);
                }
            }
            if (endpoint_resolved) {
                passport_ui_set_network(slot_ssids[active_slot_idx], resolved_host, resolved_port, false);
                if (echobean_streamer_register_device(battery_pct) == 0) {
                    registered = true;
                    consecutive_server_failures = 0;
                    mac_unreachable_since_ms = now_ms;
                } else {
                    registered = false;
                    consecutive_server_failures++;
                }
                drain_backoff_ms = 800;
                last_drain_ms = now_ms;
            }
        } else if (!now_wifi && wifi_connected) {
            wifi_connected = false;
            s_wifi_auto_reconnect = false;
            if (auto_mdns) {
                endpoint_resolved = false;
                registered = false;
            }
            passport_ui_set_network(NULL, NULL, resolved_port, false);
        }

        folotoy_key_t key = read_stable_key();

        /* Restore active brightness immediately on any key press */
        if (key != FOLOTOY_KEY_NONE) {
            last_activity_ms = now_ms;
            if (is_dimmed) {
                is_dimmed = false;
                passport_ui_set_brightness(k_brightness_steps[brightness_idx]);
            }
        }

        /* Hold DOWN > 1200ms while idle reboots cleanly into Setup Mode (USB + BLUFI) */
        if (key == FOLOTOY_KEY_DOWN && !echobean_streamer_is_recording()) {
            if (down_hold_start_ms < 0) {
                down_hold_start_ms = now_ms;
            } else if ((now_ms - down_hold_start_ms) >= HOLD_DOWN_SETUP_MS) {
                echobean_streamer_deinit();
                reboot_into_setup_mode();
            }
        } else {
            down_hold_start_ms = -1;
        }

        /* Hold UP > 1200ms while idle reboots cleanly into Outdoor BLE Phone Mode; short tap UP cycles brightness */
        if (key == FOLOTOY_KEY_UP && !echobean_streamer_is_recording()) {
            if (up_hold_start_ms < 0) {
                up_hold_start_ms = now_ms;
            } else if ((now_ms - up_hold_start_ms) >= HOLD_UP_MODE_MS) {
                passport_ui_show_toast("切换蓝牙手机模式...", 0x3B82F6, 800);
                vTaskDelay(pdMS_TO_TICKS(250));
                echobean_streamer_deinit();
                (void)esp_wifi_disconnect();
                (void)esp_wifi_stop();
                (void)esp_wifi_deinit();
                reboot_into_ble_relay_mode();
            }
        } else {
            if (prev_key == FOLOTOY_KEY_UP && up_hold_start_ms >= 0 &&
                !echobean_streamer_is_recording() &&
                (now_ms - up_hold_start_ms) < HOLD_UP_MODE_MS &&
                (now_ms - last_key_ms) >= 180) {
                last_key_ms = now_ms;
                brightness_idx = (uint8_t)((brightness_idx + 1U) % 3U);
                passport_ui_set_brightness(k_brightness_steps[brightness_idx]);
                char bmsg[32];
                snprintf(bmsg, sizeof(bmsg), "亮度: %u%%", (unsigned)k_brightness_steps[brightness_idx]);
                passport_ui_show_toast(bmsg, 0x2DD4BF, 1400);
            }
            up_hold_start_ms = -1;
        }

        if (key != FOLOTOY_KEY_NONE && prev_key == FOLOTOY_KEY_NONE && (now_ms - last_key_ms) >= 240) {
            last_key_ms = now_ms;
            switch (key) {
            case FOLOTOY_KEY_OK:
                if (echobean_streamer_is_recording()) {
                    bool was_offline = echobean_streamer_is_offline_recording();
                    ESP_LOGI(TAG, "Key OK -> stopping %s recording", was_offline ? "offline" : "online");
                    echobean_streamer_stop();
                    if (was_offline && offline_store_ok) {
                        offline_pending = echobean_offline_pending_count();
                        passport_ui_set_offline_pending(offline_pending);
                        char omsg[64];
                        snprintf(omsg, sizeof(omsg), "已存闪存 · 离线待传 %u 段", (unsigned)offline_pending);
                        passport_ui_show_toast(omsg, 0xF59E0B, 2200);
                        drain_backoff_ms = 1200;
                        last_drain_ms = now_ms;
                    }
                } else {
                    if (wifi_connected && !endpoint_resolved && auto_mdns) {
                        passport_ui_show_toast("正在查找 Mac...", 0x6366F1, 1200);
                        if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 1200) == 0) {
                            endpoint_resolved = true;
                            resolved_tls = false;
                            echobean_streamer_update_endpoint_ex(resolved_host, resolved_port, false, NULL);
                            passport_ui_set_network(slot_ssids[active_slot_idx], resolved_host, resolved_port, false);
                            registered = (echobean_streamer_register_device(battery_pct) == 0);
                        }
                    }
                    rec_start_ms = now_ms;
                    last_rec_tick_ms = now_ms;
                    passport_ui_set_recording_elapsed(0);

                    if (wifi_connected && endpoint_resolved) {
                        ESP_LOGI(TAG, "Key OK -> starting online recording");
                        if (echobean_streamer_start() != 0 && offline_store_ok) {
                            if (consecutive_server_failures < 10) {
                                consecutive_server_failures++;
                            }
                            if (consecutive_server_failures >= 2) {
                                auto_mdns = true;
                                endpoint_resolved = false;
                                registered = false;
                                passport_ui_set_network(slot_ssids[active_slot_idx], NULL, resolved_port, true);
                            }
                            ESP_LOGW(TAG, "Online WS start failed -> falling back to offline flash");
                            if (echobean_streamer_start_offline() == 0) {
                                passport_ui_show_toast("连接超时 · 已转离线录音", 0xF59E0B, 2000);
                            }
                        }
                    } else if (offline_store_ok) {
                        ESP_LOGI(TAG, "Key OK -> starting offline flash recording");
                        if (echobean_streamer_start_offline() == 0) {
                            passport_ui_show_toast("离线录音中 · 存入闪存", 0xF59E0B, 1800);
                        }
                    } else {
                        passport_ui_show_toast("未连接网络", 0xEF4444, 1800);
                    }
                }
                break;
            case FOLOTOY_KEY_UP:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key UP -> marking highlight");
                    if (echobean_streamer_send_highlight("passport_up_key") == 0) {
                        passport_ui_flash_highlight();
                    }
                }
                break;
            case FOLOTOY_KEY_DOWN:
                if (echobean_streamer_is_recording()) {
                    bool is_off = echobean_streamer_is_offline_recording();
                    ESP_LOGI(TAG, "Key DOWN -> flushing current %s chunk", is_off ? "offline" : "online");
                    echobean_streamer_send_flush();
                    if (is_off && offline_store_ok) {
                        passport_ui_show_toast("已分段存入闪存", 0xF59E0B, 1500);
                    } else {
                        passport_ui_show_toast("正在提交本段...", 0x2DD4BF, 1500);
                    }
                } else {
                    passport_ui_show_toast("长按 DN 进入配网", 0x94A3B8, 1200);
                }
                break;
            default:
                break;
            }
        }
        prev_key = key;

        /* Live 1-second elapsed timer during recording */
        if (echobean_streamer_is_recording()) {
            last_activity_ms = now_ms;
            if ((now_ms - last_rec_tick_ms) >= 1000) {
                last_rec_tick_ms = now_ms;
                passport_ui_set_recording_elapsed((uint32_t)((now_ms - rec_start_ms) / 1000LL));
                if (offline_store_ok && echobean_streamer_is_offline_recording()) {
                    size_t cur_pending = echobean_offline_pending_count();
                    if (cur_pending != offline_pending) {
                        offline_pending = cur_pending;
                        passport_ui_set_offline_pending(offline_pending);
                    }
                }
            }
        } else if (!is_dimmed && (now_ms - last_activity_ms) >= AUTO_DIM_IDLE_MS) {
            is_dimmed = true;
            passport_ui_set_brightness(DIM_BRIGHTNESS_PCT);
        }

        /* Auto-restore highlight border & temporary toasts */
        passport_ui_tick(now_ms);

        /* Sync UI counter if USB serial drained an offline slot in background */
        if (offline_store_ok && !echobean_streamer_is_recording()) {
            size_t cur_pending = echobean_offline_pending_count();
            if (cur_pending != offline_pending) {
                offline_pending = cur_pending;
                passport_ui_set_offline_pending(offline_pending);
            }
        }

        /* Background 3-slot Wi-Fi failover retry when disconnected and idle */
        if (!wifi_connected && !echobean_streamer_is_recording() && wifi_slot_count > 0 &&
            (now_ms - last_wifi_retry_ms) >= WIFI_FAILOVER_RETRY_MS) {
            last_wifi_retry_ms = now_ms;
            active_slot_idx = (active_slot_idx + 1U) % wifi_slot_count;
            ESP_LOGI(TAG, "Background Wi-Fi failover -> slot %u/%u (%s)",
                     (unsigned)(active_slot_idx + 1), (unsigned)wifi_slot_count, slot_ssids[active_slot_idx]);
            connect_wifi_slot(slot_ssids[active_slot_idx], slot_passes[active_slot_idx]);
        }

        /* Periodic mDNS auto-discovery retry when Wi-Fi is up and Mac IP is unresolved */
        if (wifi_connected && auto_mdns && !endpoint_resolved && !echobean_streamer_is_recording() &&
            (now_ms - last_mdns_retry_ms) >= 5000) {
            last_mdns_retry_ms = now_ms;
            if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 1500) == 0) {
                endpoint_resolved = true;
                resolved_tls = false;
                echobean_streamer_update_endpoint_ex(resolved_host, resolved_port, false, NULL);
                passport_ui_set_network(slot_ssids[active_slot_idx], resolved_host, resolved_port, false);
                if (echobean_streamer_register_device(battery_pct) == 0) {
                    registered = true;
                    consecutive_server_failures = 0;
                    mac_unreachable_since_ms = now_ms;
                } else {
                    registered = false;
                    consecutive_server_failures++;
                }
                drain_backoff_ms = 800;
                last_drain_ms = now_ms;
            }
        }

        /* Seamless auto-drain of pending 5MB Flash offline recordings when Mac is reachable */
        if (offline_store_ok && wifi_connected && endpoint_resolved &&
            !echobean_streamer_is_recording() &&
            !echobean_offline_is_usb_sync_busy(4000) &&
            echobean_offline_pending_count() > 0 &&
            (now_ms - last_drain_ms) >= drain_backoff_ms) {
            last_drain_ms = now_ms;
            passport_ui_set_status(
                ECHOBEAN_STATE_SYNCING,
                echobean_streamer_get_committed_count(),
                battery_pct,
                "Syncing");
            passport_ui_show_toast("正在上传离线录音...", 0x6366F1, 4000);

            int urc = echobean_streamer_upload_offline_slot(battery_pct);
            offline_pending = echobean_offline_pending_count();
            passport_ui_set_offline_pending(offline_pending);
            passport_ui_set_status(
                ECHOBEAN_STATE_IDLE,
                echobean_streamer_get_committed_count(),
                battery_pct,
                "Idle");

            if (urc == 0) {
                consecutive_server_failures = 0;
                mac_unreachable_since_ms = now_ms;
                drain_backoff_ms = 500;
                if (offline_pending == 0) {
                    passport_ui_show_toast("离线录音已全部同步", 0x2DD4BF, 2400);
                } else {
                    char dmsg[64];
                    snprintf(dmsg, sizeof(dmsg), "已传 1 段 · 离线待传 %u 段", (unsigned)offline_pending);
                    passport_ui_show_toast(dmsg, 0x2DD4BF, 2000);
                }
            } else if (urc < 0) {
                drain_backoff_ms = 15000;
                if (consecutive_server_failures < 10) {
                    consecutive_server_failures++;
                }
                if (auto_mdns || consecutive_server_failures >= 2) {
                    auto_mdns = true;
                    endpoint_resolved = false;
                    registered = false;
                    passport_ui_set_network(slot_ssids[active_slot_idx], NULL, resolved_port, true);
                }
            }
        }

        /* Periodic CW2017 battery telemetry every 30 seconds */
        if ((now_ms - last_heartbeat_ms) >= 30000) {
            last_heartbeat_ms = now_ms;
            int fresh = refresh_battery_ui();
            if (fresh >= 0) {
                battery_pct = fresh;
            }
            if (wifi_connected && endpoint_resolved) {
                if (!registered) {
                    if (echobean_streamer_register_device(battery_pct) == 0) {
                        registered = true;
                        consecutive_server_failures = 0;
                        mac_unreachable_since_ms = now_ms;
                    } else if (consecutive_server_failures < 10) {
                        consecutive_server_failures++;
                    }
                } else if (echobean_streamer_send_heartbeat(battery_pct) == 0) {
                    consecutive_server_failures = 0;
                    mac_unreachable_since_ms = now_ms;
                } else {
                    if (consecutive_server_failures < 10) {
                        consecutive_server_failures++;
                    }
                    if (auto_mdns || consecutive_server_failures >= 2) {
                        auto_mdns = true;
                        endpoint_resolved = false;
                        registered = false;
                        passport_ui_set_network(slot_ssids[active_slot_idx], NULL, resolved_port, true);
                    }
                }
            }
        }

        /* Automatic failover from Wi-Fi Mode -> BLE Sync Mode when Mac stays unreachable
         * (e.g. campus/isolated Wi-Fi or outside LAN), so Mac CoreBluetooth or iPhone BLE
         * can immediately sync live audio & offline Flash slots. */
        bool mac_ready = wifi_connected && endpoint_resolved && (registered || consecutive_server_failures == 0);
        if (mac_ready) {
            mac_unreachable_since_ms = now_ms;
        } else if (!echobean_streamer_is_recording() &&
                   !echobean_offline_is_usb_sync_busy(4000)) {
            int64_t failover_ms = (offline_pending > 0)
                ? WIFI_NO_MAC_FAILOVER_OFFLINE_MS
                : WIFI_NO_MAC_FAILOVER_IDLE_MS;
            if ((now_ms - mac_unreachable_since_ms) >= failover_ms) {
                ESP_LOGW(TAG, "Mac unreachable on Wi-Fi (%lld ms, wifi=%d, pending=%u) -> switching to BLE Sync Mode",
                         (long long)(now_ms - mac_unreachable_since_ms),
                         wifi_connected ? 1 : 0,
                         (unsigned)offline_pending);
                passport_ui_show_toast(wifi_connected ? "未连 Mac · 切换蓝牙" : "未连 Wi-Fi · 切换蓝牙", 0x3B82F6, 1200);
                echobean_streamer_deinit();
                (void)esp_wifi_disconnect();
                (void)esp_wifi_stop();
                (void)esp_wifi_deinit();
                vTaskDelay(pdMS_TO_TICKS(250));
                reboot_into_ble_mode(
                    BLE_AUTO_FAILOVER_MAGIC,
                    "Auto-failover to BLE 5.0 Sync Mode (Mac unreachable on Wi-Fi)...");
            }
        }

        vTaskDelay(pdMS_TO_TICKS(25));
    }
}
