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
#include "echobean_blufi.h"
#include "echobean_provisioning.h"
#include "echobean_streamer.h"
#include "passport_ui.h"

#define ECHOBEAN_FW_VERSION   "1.3.1"
#define SETUP_BOOT_MAGIC      0xE5B00701UL

#ifndef CONFIG_ECHOBEAN_DEVICE_ID
#define CONFIG_ECHOBEAN_DEVICE_ID "folotoy-passport-01"
#endif
#ifndef CONFIG_ECHOBEAN_CHUNK_SEC
#define CONFIG_ECHOBEAN_CHUNK_SEC 15
#endif

static const char *TAG = "passport_main";

#define WIFI_CONNECTED_BIT    BIT0
#define HOLD_DOWN_SETUP_MS    1200
#define AUTO_DIM_IDLE_MS      30000
#define DIM_BRIGHTNESS_PCT    18

static const uint8_t k_brightness_steps[3] = {90, 55, 28};

static EventGroupHandle_t s_wifi_events;
static i2c_master_bus_handle_t s_i2c_bus;
static adc_oneshot_unit_handle_t s_adc_handle;
static adc_cali_handle_t s_adc_cali_handle;
static bool s_adc_calibrated;
static RTC_NOINIT_ATTR uint32_t s_setup_boot_magic;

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
        esp_wifi_connect();
    } else if (base == WIFI_EVENT && event_id == WIFI_EVENT_STA_DISCONNECTED) {
        xEventGroupClearBits(s_wifi_events, WIFI_CONNECTED_BIT);
        esp_wifi_connect();
    } else if (base == IP_EVENT && event_id == IP_EVENT_STA_GOT_IP) {
        xEventGroupSetBits(s_wifi_events, WIFI_CONNECTED_BIT);
    }
}

static void init_wifi_sta(const echobean_prov_config_t *prov)
{
    s_wifi_events = xEventGroupCreate();
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_netif_create_default_wifi_sta();

    wifi_init_config_t cfg = WIFI_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_wifi_init(&cfg));
    ESP_ERROR_CHECK(esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, &wifi_event_handler, NULL));
    ESP_ERROR_CHECK(esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, &wifi_event_handler, NULL));

    wifi_config_t wifi_cfg = {0};
    size_t ssid_len = strnlen(prov->wifi_ssid, sizeof(wifi_cfg.sta.ssid));
    size_t pass_len = strnlen(prov->wifi_pass, sizeof(wifi_cfg.sta.password));
    memcpy(wifi_cfg.sta.ssid, prov->wifi_ssid, ssid_len);
    memcpy(wifi_cfg.sta.password, prov->wifi_pass, pass_len);
    wifi_cfg.sta.threshold.authmode = (pass_len > 0) ? WIFI_AUTH_WPA_WPA2_PSK : WIFI_AUTH_OPEN;

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_STA, &wifi_cfg));
    ESP_ERROR_CHECK(esp_wifi_start());
    ESP_ERROR_CHECK(esp_wifi_set_ps(WIFI_PS_NONE));
}

static void __attribute__((noreturn)) reboot_into_setup_mode(void)
{
    ESP_LOGI(TAG, "Rebooting into effortless Setup Mode (USB + BLUFI)...");
    s_setup_boot_magic = SETUP_BOOT_MAGIC;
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
                    selected = (passport_setup_option_t)(((int)selected + 2) % 3);
                    passport_ui_set_setup_selection(selected);
                } else if (key == FOLOTOY_KEY_DOWN) {
                    selected = (passport_setup_option_t)(((int)selected + 1) % 3);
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
                    } else {
                        ESP_LOGI(TAG, "OK on SoftAP option -> switching to SoftAP portal");
                        echobean_blufi_stop();
                        echobean_blufi_release_bt_mem();
                        passport_ui_show_setup_ap(ECHOBEAN_PROV_AP_SSID, "http://" ECHOBEAN_PROV_AP_IP);
                        echobean_prov_start_softap_portal(cfg);
                        in_softap_fallback = true;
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

void app_main(void)
{
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ESP_ERROR_CHECK(nvs_flash_init());
    }

    bool requested_setup = (esp_reset_reason() == ESP_RST_SW && s_setup_boot_magic == SETUP_BOOT_MAGIC);
    s_setup_boot_magic = 0;

    init_gpio0_adc_buttons();
    init_shared_i2c_bus();
    passport_ui_init();

    /* Immediately display real CW2017 battery % on first screen (even in Setup Mode) */
    int boot_battery_pct = refresh_battery_ui();

    echobean_prov_config_t prov_cfg;
    echobean_prov_load_config(&prov_cfg);

    /* Start USB-Serial/JTAG provisioning listener early so 1-click Mac setup always works */
    echobean_prov_set_serial_event_cb(on_serial_prov_event, NULL);
    echobean_prov_start_serial_listener(CONFIG_ECHOBEAN_DEVICE_ID, ECHOBEAN_FW_VERSION, &prov_cfg);

    if (requested_setup || !echobean_prov_has_wifi_creds(&prov_cfg) || sample_raw_key() == FOLOTOY_KEY_DOWN) {
        enter_setup_mode(&prov_cfg);
    }

    /* Normal recording boot: free BLE controller + host SRAM (~40KB) before Wi-Fi/WS/Audio */
    echobean_blufi_release_bt_mem();

    passport_ui_set_network(prov_cfg.wifi_ssid, NULL, prov_cfg.server_port, false);
    init_wifi_sta(&prov_cfg);

    ESP_LOGI(TAG, "Waiting for Wi-Fi connection (%s)...", prov_cfg.wifi_ssid);
    int64_t down_hold_start_ms = -1;
    while ((xEventGroupWaitBits(s_wifi_events, WIFI_CONNECTED_BIT, pdFALSE, pdTRUE, pdMS_TO_TICKS(30)) & WIFI_CONNECTED_BIT) == 0) {
        int64_t now_ms = esp_timer_get_time() / 1000LL;
        if (read_stable_key() == FOLOTOY_KEY_DOWN) {
            if (down_hold_start_ms < 0) {
                down_hold_start_ms = now_ms;
            } else if ((now_ms - down_hold_start_ms) >= HOLD_DOWN_SETUP_MS) {
                reboot_into_setup_mode();
            }
        } else {
            down_hold_start_ms = -1;
        }
    }

    char resolved_host[64] = {0};
    uint16_t resolved_port = prov_cfg.server_port ? prov_cfg.server_port : ECHOBEAN_PROV_DEFAULT_PORT;
    bool auto_mdns = echobean_prov_host_is_auto(&prov_cfg);
    bool endpoint_resolved = false;

    if (auto_mdns) {
        passport_ui_set_network(prov_cfg.wifi_ssid, NULL, resolved_port, true);
        if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 3000) == 0) {
            endpoint_resolved = true;
        }
    } else {
        snprintf(resolved_host, sizeof(resolved_host), "%s", prov_cfg.server_host);
        endpoint_resolved = true;
    }

    echobean_streamer_config_t streamer_cfg = {
        .host = endpoint_resolved ? resolved_host : "auto",
        .port = resolved_port,
        .device_id = CONFIG_ECHOBEAN_DEVICE_ID,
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
    if (endpoint_resolved) {
        passport_ui_set_network(prov_cfg.wifi_ssid, resolved_host, resolved_port, false);
        registered = (echobean_streamer_register_device(battery_pct) == 0);
    } else {
        passport_ui_set_network(prov_cfg.wifi_ssid, NULL, resolved_port, true);
    }
    passport_ui_set_status(ECHOBEAN_STATE_IDLE, 0, battery_pct, "Idle");

    folotoy_key_t prev_key = FOLOTOY_KEY_NONE;
    down_hold_start_ms = -1;
    int64_t last_key_ms = 0;
    int64_t last_activity_ms = esp_timer_get_time() / 1000LL;
    int64_t last_heartbeat_ms = last_activity_ms;
    int64_t last_mdns_retry_ms = last_activity_ms;
    int64_t rec_start_ms = 0;
    int64_t last_rec_tick_ms = 0;
    uint8_t brightness_idx = 0;
    bool is_dimmed = false;

    ESP_LOGI(TAG, "Ready. OK=Rec/Stop, UP=Highlight/Brightness, DOWN=Flush/Hold-Setup.");

    while (true) {
        int64_t now_ms = esp_timer_get_time() / 1000LL;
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

        if (key != FOLOTOY_KEY_NONE && prev_key == FOLOTOY_KEY_NONE && (now_ms - last_key_ms) >= 240) {
            last_key_ms = now_ms;
            switch (key) {
            case FOLOTOY_KEY_OK:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key OK -> stopping recording");
                    echobean_streamer_stop();
                } else {
                    if (!endpoint_resolved && auto_mdns) {
                        passport_ui_show_toast("正在查找 Mac...", 0x6366F1, 1500);
                        if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 1500) == 0) {
                            endpoint_resolved = true;
                            echobean_streamer_update_endpoint(resolved_host, resolved_port, NULL);
                            passport_ui_set_network(prov_cfg.wifi_ssid, resolved_host, resolved_port, false);
                            registered = (echobean_streamer_register_device(battery_pct) == 0);
                        }
                    }
                    ESP_LOGI(TAG, "Key OK -> starting recording");
                    rec_start_ms = now_ms;
                    last_rec_tick_ms = now_ms;
                    passport_ui_set_recording_elapsed(0);
                    echobean_streamer_start();
                }
                break;
            case FOLOTOY_KEY_UP:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key UP -> sending highlight");
                    if (echobean_streamer_send_highlight("passport_up_key") == 0) {
                        passport_ui_flash_highlight();
                    }
                } else {
                    /* Idle ergonomics: tap UP cycles screen brightness */
                    brightness_idx = (uint8_t)((brightness_idx + 1U) % 3U);
                    passport_ui_set_brightness(k_brightness_steps[brightness_idx]);
                    char bmsg[32];
                    snprintf(bmsg, sizeof(bmsg), "亮度: %u%%", (unsigned)k_brightness_steps[brightness_idx]);
                    passport_ui_show_toast(bmsg, 0x2DD4BF, 1400);
                }
                break;
            case FOLOTOY_KEY_DOWN:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key DOWN -> flushing current chunk");
                    passport_ui_show_toast("正在提交本段...", 0x2DD4BF, 1500);
                    echobean_streamer_send_flush();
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
            }
        } else if (!is_dimmed && (now_ms - last_activity_ms) >= AUTO_DIM_IDLE_MS) {
            is_dimmed = true;
            passport_ui_set_brightness(DIM_BRIGHTNESS_PCT);
        }

        /* Auto-restore highlight border & temporary toasts */
        passport_ui_tick(now_ms);

        /* Periodic mDNS auto-discovery retry when Mac IP is not yet resolved */
        if (auto_mdns && !endpoint_resolved && !echobean_streamer_is_recording() &&
            (now_ms - last_mdns_retry_ms) >= 5000) {
            last_mdns_retry_ms = now_ms;
            if (echobean_prov_discover_server(resolved_host, sizeof(resolved_host), &resolved_port, 1500) == 0) {
                endpoint_resolved = true;
                echobean_streamer_update_endpoint(resolved_host, resolved_port, NULL);
                passport_ui_set_network(prov_cfg.wifi_ssid, resolved_host, resolved_port, false);
                registered = (echobean_streamer_register_device(battery_pct) == 0);
            }
        }

        /* Periodic CW2017 battery telemetry every 30 seconds */
        if ((now_ms - last_heartbeat_ms) >= 30000) {
            last_heartbeat_ms = now_ms;
            int fresh = refresh_battery_ui();
            if (fresh >= 0) {
                battery_pct = fresh;
            }
            if (endpoint_resolved) {
                if (!registered) {
                    registered = (echobean_streamer_register_device(battery_pct) == 0);
                } else if (echobean_streamer_send_heartbeat(battery_pct) != 0 && auto_mdns) {
                    endpoint_resolved = false;
                    registered = false;
                    passport_ui_set_network(prov_cfg.wifi_ssid, NULL, resolved_port, true);
                }
            }
        }

        vTaskDelay(pdMS_TO_TICKS(25));
    }
}
