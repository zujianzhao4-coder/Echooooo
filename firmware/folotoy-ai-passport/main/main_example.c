#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/event_groups.h"
#include "freertos/task.h"

#include "driver/gpio.h"
#include "driver/ledc.h"
#include "esp_adc/adc_cali.h"
#include "esp_adc/adc_cali_scheme.h"
#include "esp_adc/adc_oneshot.h"
#include "esp_err.h"
#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_timer.h"
#include "esp_wifi.h"
#include "nvs_flash.h"

#include "bsp_pins.h"
#include "echobean_streamer.h"

#if __has_include("config.h")
#include "config.h"
#endif

#ifndef CONFIG_ECHOBEAN_WIFI_SSID
#define CONFIG_ECHOBEAN_WIFI_SSID "YourWiFiSSID"
#endif
#ifndef CONFIG_ECHOBEAN_WIFI_PASS
#define CONFIG_ECHOBEAN_WIFI_PASS "YourWiFiPassword"
#endif
#ifndef CONFIG_ECHOBEAN_SERVER_HOST
#define CONFIG_ECHOBEAN_SERVER_HOST "192.168.1.100"
#endif
#ifndef CONFIG_ECHOBEAN_SERVER_PORT
#define CONFIG_ECHOBEAN_SERVER_PORT 8765
#endif
#ifndef CONFIG_ECHOBEAN_DEVICE_ID
#define CONFIG_ECHOBEAN_DEVICE_ID "folotoy-passport-01"
#endif
#ifndef CONFIG_ECHOBEAN_DEVICE_NAME
#define CONFIG_ECHOBEAN_DEVICE_NAME "FoloToy AI Passport"
#endif
#ifndef CONFIG_ECHOBEAN_DEVICE_TOKEN
#define CONFIG_ECHOBEAN_DEVICE_TOKEN ""
#endif
#ifndef CONFIG_ECHOBEAN_CHUNK_SEC
#define CONFIG_ECHOBEAN_CHUNK_SEC 15
#endif

static const char *TAG = "passport_main";

#define WIFI_CONNECTED_BIT BIT0

static EventGroupHandle_t s_wifi_events;
static adc_oneshot_unit_handle_t s_adc_handle;
static adc_cali_handle_t s_adc_cali_handle;
static bool s_adc_calibrated;

/* Hook for FoloToy/ai-passport ST7789P3 esp_lcd / LVGL status bar update */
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

    /*
     * When integrating inside FoloToy/ai-passport BSP or xiaozhi-esp32, update
     * your ST7789P3 LVGL label here (wrapped in lvgl_port_lock):
     *   passport_ui_set_status(status_text, battery_pct);
     */
}

static void init_lcd_backlight_pwm(void)
{
    ledc_timer_config_t timer_cfg = {
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .duty_resolution = LEDC_TIMER_10_BIT,
        .timer_num = LEDC_TIMER_0,
        .freq_hz = 5000,
        .clk_cfg = LEDC_AUTO_CLK,
    };
    if (ledc_timer_config(&timer_cfg) == ESP_OK) {
        ledc_channel_config_t ch_cfg = {
            .gpio_num = FOLOTOY_LCD_BL_GPIO,
            .speed_mode = LEDC_LOW_SPEED_MODE,
            .channel = LEDC_CHANNEL_0,
            .intr_type = LEDC_INTR_DISABLE,
            .timer_sel = LEDC_TIMER_0,
            .duty = 768, /* ~75% brightness */
            .hpoint = 0,
        };
        ledc_channel_config(&ch_cfg);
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

static folotoy_key_t read_debounced_key(void)
{
    int raw = 0;
    if (adc_oneshot_read(s_adc_handle, ADC_CHANNEL_0, &raw) != ESP_OK) {
        return FOLOTOY_KEY_NONE;
    }
    int mv = 0;
    if (s_adc_calibrated && adc_cali_raw_to_voltage(s_adc_cali_handle, raw, &mv) == ESP_OK) {
        return echobean_adc_mv_to_key(mv);
    }
    /* Approximate uncalibrated fallback for 12dB attenuation (~3300 mV full scale) */
    mv = (raw * 3300) / 4095;
    return echobean_adc_mv_to_key(mv);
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

static void init_wifi_sta(void)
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
    snprintf((char *)wifi_cfg.sta.ssid, sizeof(wifi_cfg.sta.ssid), "%s", CONFIG_ECHOBEAN_WIFI_SSID);
    snprintf((char *)wifi_cfg.sta.password, sizeof(wifi_cfg.sta.password), "%s", CONFIG_ECHOBEAN_WIFI_PASS);
    wifi_cfg.sta.threshold.authmode = WIFI_AUTH_WPA2_PSK;

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_STA, &wifi_cfg));
    ESP_ERROR_CHECK(esp_wifi_start());
    ESP_ERROR_CHECK(esp_wifi_set_ps(WIFI_PS_NONE));
}

void app_main(void)
{
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ESP_ERROR_CHECK(nvs_flash_init());
    }

    init_lcd_backlight_pwm();
    init_gpio0_adc_buttons();
    init_wifi_sta();

    ESP_LOGI(TAG, "Waiting for Wi-Fi connection...");
    xEventGroupWaitBits(s_wifi_events, WIFI_CONNECTED_BIT, pdFALSE, pdTRUE, portMAX_DELAY);

    echobean_streamer_config_t streamer_cfg = {
        .host = CONFIG_ECHOBEAN_SERVER_HOST,
        .port = (uint16_t)CONFIG_ECHOBEAN_SERVER_PORT,
        .device_id = CONFIG_ECHOBEAN_DEVICE_ID,
        .device_name = CONFIG_ECHOBEAN_DEVICE_NAME,
        .firmware_version = "1.0.0",
        .auth_token = CONFIG_ECHOBEAN_DEVICE_TOKEN,
        .chunk_sec = (uint16_t)CONFIG_ECHOBEAN_CHUNK_SEC,
        .use_adpcm = true,
        .init_audio_hw = true,
        .shared_i2c_bus = NULL,
        .status_cb = on_echobean_status,
        .status_user_ctx = NULL,
    };

    if (echobean_streamer_init(&streamer_cfg) != 0) {
        ESP_LOGE(TAG, "Failed to initialize EchoBean streamer");
        return;
    }

    int battery_pct = 100;
    float vcell_mv = 0.0f;
    if (echobean_cw2017_read_soc(NULL, &battery_pct, &vcell_mv) == 0) {
        ESP_LOGI(TAG, "CW2017 initial SOC: %d%% (%.1f mV)", battery_pct, vcell_mv);
    }
    echobean_streamer_register_device(battery_pct);

    folotoy_key_t prev_key = FOLOTOY_KEY_NONE;
    int64_t last_key_ms = 0;
    int64_t last_heartbeat_ms = esp_timer_get_time() / 1000LL;

    ESP_LOGI(TAG, "Ready. Press OK (start/stop), UP (highlight), DOWN (flush).");

    while (true) {
        int64_t now_ms = esp_timer_get_time() / 1000LL;
        folotoy_key_t key = read_debounced_key();

        if (key != FOLOTOY_KEY_NONE && prev_key == FOLOTOY_KEY_NONE && (now_ms - last_key_ms) >= 250) {
            last_key_ms = now_ms;
            switch (key) {
            case FOLOTOY_KEY_OK:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key OK -> stopping recording");
                    echobean_streamer_stop();
                } else {
                    ESP_LOGI(TAG, "Key OK -> starting recording");
                    echobean_streamer_start();
                }
                break;
            case FOLOTOY_KEY_UP:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key UP -> sending highlight");
                    echobean_streamer_send_highlight("passport_up_key");
                }
                break;
            case FOLOTOY_KEY_DOWN:
                if (echobean_streamer_is_recording()) {
                    ESP_LOGI(TAG, "Key DOWN -> flushing current chunk");
                    echobean_streamer_send_flush();
                }
                break;
            default:
                break;
            }
        }
        prev_key = key;

        /* Periodic CW2017 battery telemetry every 30 seconds */
        if ((now_ms - last_heartbeat_ms) >= 30000) {
            last_heartbeat_ms = now_ms;
            if (echobean_cw2017_read_soc(NULL, &battery_pct, &vcell_mv) == 0) {
                ESP_LOGD(TAG, "CW2017 SOC=%d%% (%.1f mV)", battery_pct, vcell_mv);
            }
            echobean_streamer_send_heartbeat(battery_pct);
        }

        vTaskDelay(pdMS_TO_TICKS(30));
    }
}
