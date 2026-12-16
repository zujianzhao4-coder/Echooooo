#include "echobean_blufi.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ============================================================================
 * Portable Pure-C Helpers (host-testable)
 * ============================================================================ */

void echobean_blufi_merge_wifi_creds(
    const echobean_prov_config_t *base_cfg,
    const char *ssid,
    const char *password,
    echobean_prov_config_t *out_cfg)
{
    if (!out_cfg) {
        return;
    }
    if (base_cfg) {
        *out_cfg = *base_cfg;
    } else {
        memset(out_cfg, 0, sizeof(*out_cfg));
    }

    snprintf(out_cfg->wifi_ssid, sizeof(out_cfg->wifi_ssid), "%s", ssid ? ssid : "");
    snprintf(out_cfg->wifi_pass, sizeof(out_cfg->wifi_pass), "%s", password ? password : "");

    if (out_cfg->server_host[0] == '\0') {
        snprintf(out_cfg->server_host, sizeof(out_cfg->server_host), "auto");
    }
    if (out_cfg->server_port == 0) {
        out_cfg->server_port = ECHOBEAN_PROV_DEFAULT_PORT;
    }
    if (out_cfg->device_name[0] == '\0') {
        snprintf(out_cfg->device_name, sizeof(out_cfg->device_name), "FoloToy AI Passport");
    }
}

/* ============================================================================
 * ESP-IDF v5.5 NimBLE BLUFI Implementation (adapted from FoloToy/ai-passport)
 * ============================================================================ */

#ifdef ESP_PLATFORM

#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#include "esp_blufi.h"
#include "esp_blufi_api.h"
#include "esp_bt.h"
#include "esp_crc.h"
#include "esp_err.h"
#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_random.h"
#include "esp_system.h"
#include "esp_wifi.h"
#include "esp_wifi_default.h"
#include "host/ble_hs.h"
#include "mbedtls/aes.h"
#include "mbedtls/dhm.h"
#include "mbedtls/md5.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "services/gap/ble_svc_gap.h"

static const char *TAG = "echobean_blufi";

#define BLUFI_AP_LIST_COUNT     16
#define SEC_TYPE_DH_PARAM_LEN   0x00
#define SEC_TYPE_DH_PARAM_DATA  0x01
#define DH_KEY_LEN              128
#define DH_PARAM_LEN_MAX        1024
#define PSK_LEN                 16

extern void btc_blufi_report_error(esp_blufi_error_state_t state);

typedef struct {
    uint8_t public_key[DH_KEY_LEN];
    uint8_t shared_key[DH_KEY_LEN];
    size_t shared_len;
    uint8_t psk[PSK_LEN];
    uint8_t *dh_param;
    int dh_param_len;
    uint8_t iv[16];
    mbedtls_dhm_context dhm;
    mbedtls_aes_context aes;
} blufi_sec_ctx_t;

static blufi_sec_ctx_t *s_sec = NULL;

static echobean_prov_config_t s_base_cfg;
static echobean_blufi_state_cb_t s_state_cb = NULL;
static void *s_state_user_ctx = NULL;

static esp_netif_t *s_sta_netif = NULL;
static esp_event_handler_instance_t s_wifi_handler = NULL;
static esp_event_handler_instance_t s_ip_handler = NULL;
static wifi_config_t s_sta_config;
static char s_pending_ssid[33];
static char s_pending_pass[65];

static bool s_active = false;
static bool s_wifi_started = false;
static bool s_wifi_handler_registered = false;
static bool s_ip_handler_registered = false;
static bool s_host_initialized = false;
static bool s_host_running = false;
static bool s_gatt_initialized = false;
static bool s_btc_initialized = false;
static bool s_profile_initialized = false;
static bool s_ble_connected = false;
static bool s_wifi_connecting = false;
static bool s_wifi_got_ip = false;
static bool s_reconnect_after_disconnect = false;
static bool s_reboot_scheduled = false;
static SemaphoreHandle_t s_host_stopped = NULL;

static void notify_state(echobean_blufi_state_t state, const char *detail)
{
    if (s_state_cb) {
        s_state_cb(state, detail, s_state_user_ctx);
    }
}

/* ---- BLUFI DHM + AES-CFB128 + MD5 Security ---- */

static int blufi_random_bytes(void *state, unsigned char *output, size_t len)
{
    (void)state;
    esp_fill_random(output, len);
    return 0;
}

static void blufi_sec_deinit(void)
{
    if (!s_sec) {
        return;
    }
    free(s_sec->dh_param);
    mbedtls_dhm_free(&s_sec->dhm);
    mbedtls_aes_free(&s_sec->aes);
    memset(s_sec, 0, sizeof(*s_sec));
    free(s_sec);
    s_sec = NULL;
}

static int blufi_sec_init(void)
{
    blufi_sec_deinit();
    s_sec = calloc(1, sizeof(*s_sec));
    if (!s_sec) {
        return -1;
    }
    mbedtls_dhm_init(&s_sec->dhm);
    mbedtls_aes_init(&s_sec->aes);
    return 0;
}

static void blufi_negotiate(
    uint8_t *data,
    int len,
    uint8_t **output_data,
    int *output_len,
    bool *need_free)
{
    if (!data || len < 3) {
        btc_blufi_report_error(ESP_BLUFI_DATA_FORMAT_ERROR);
        return;
    }
    if (!s_sec) {
        btc_blufi_report_error(ESP_BLUFI_INIT_SECURITY_ERROR);
        return;
    }

    if (data[0] == SEC_TYPE_DH_PARAM_LEN) {
        int param_len = (data[1] << 8) | data[2];
        if (param_len <= 0 || param_len > DH_PARAM_LEN_MAX) {
            btc_blufi_report_error(ESP_BLUFI_DH_PARAM_ERROR);
            return;
        }
        free(s_sec->dh_param);
        s_sec->dh_param = malloc((size_t)param_len);
        if (!s_sec->dh_param) {
            s_sec->dh_param_len = 0;
            btc_blufi_report_error(ESP_BLUFI_DH_MALLOC_ERROR);
            return;
        }
        s_sec->dh_param_len = param_len;
        return;
    }

    if (data[0] != SEC_TYPE_DH_PARAM_DATA || !s_sec->dh_param ||
        len < s_sec->dh_param_len + 1) {
        btc_blufi_report_error(ESP_BLUFI_DH_PARAM_ERROR);
        return;
    }

    memcpy(s_sec->dh_param, data + 1, (size_t)s_sec->dh_param_len);
    uint8_t *param = s_sec->dh_param;
    int rc = mbedtls_dhm_read_params(&s_sec->dhm, &param, param + s_sec->dh_param_len);
    free(s_sec->dh_param);
    s_sec->dh_param = NULL;
    if (rc != 0) {
        ESP_LOGE(TAG, "DH read_params failed: %d", rc);
        btc_blufi_report_error(ESP_BLUFI_READ_PARAM_ERROR);
        return;
    }

    int dh_len = (int)mbedtls_dhm_get_len(&s_sec->dhm);
    if (dh_len <= 0 || dh_len > DH_KEY_LEN) {
        btc_blufi_report_error(ESP_BLUFI_DH_PARAM_ERROR);
        return;
    }

    rc = mbedtls_dhm_make_public(
        &s_sec->dhm,
        (size_t)dh_len,
        s_sec->public_key,
        DH_KEY_LEN,
        blufi_random_bytes,
        NULL);
    if (rc == 0) {
        rc = mbedtls_dhm_calc_secret(
            &s_sec->dhm,
            s_sec->shared_key,
            DH_KEY_LEN,
            &s_sec->shared_len,
            blufi_random_bytes,
            NULL);
    }
    if (rc != 0) {
        ESP_LOGE(TAG, "DH keygen failed: %d", rc);
        btc_blufi_report_error(ESP_BLUFI_DH_PARAM_ERROR);
        return;
    }

    rc = mbedtls_md5(s_sec->shared_key, s_sec->shared_len, s_sec->psk);
    if (rc != 0) {
        btc_blufi_report_error(ESP_BLUFI_CALC_MD5_ERROR);
        return;
    }
    rc = mbedtls_aes_setkey_enc(&s_sec->aes, s_sec->psk, PSK_LEN * 8);
    if (rc != 0) {
        btc_blufi_report_error(ESP_BLUFI_INIT_SECURITY_ERROR);
        return;
    }

    *output_data = s_sec->public_key;
    *output_len = dh_len;
    *need_free = false;
}

static int blufi_crypt(bool encrypt, uint8_t iv8, uint8_t *data, int len)
{
    if (!s_sec || !data || len < 0) {
        return -1;
    }
    size_t offset = 0;
    uint8_t iv[16];
    memcpy(iv, s_sec->iv, sizeof(iv));
    iv[0] = iv8;
    int mode = encrypt ? MBEDTLS_AES_ENCRYPT : MBEDTLS_AES_DECRYPT;
    return mbedtls_aes_crypt_cfb128(&s_sec->aes, mode, (size_t)len, &offset, iv, data, data) == 0
        ? len
        : -1;
}

static int blufi_encrypt(uint8_t iv8, uint8_t *data, int len)
{
    return blufi_crypt(true, iv8, data, len);
}

static int blufi_decrypt(uint8_t iv8, uint8_t *data, int len)
{
    return blufi_crypt(false, iv8, data, len);
}

static uint16_t blufi_checksum(uint8_t iv8, uint8_t *data, int len)
{
    (void)iv8;
    return esp_crc16_be(0, data, (uint32_t)len);
}

/* ---- Wi-Fi + BLUFI Event State Machine ---- */

static void blufi_reboot_task(void *arg)
{
    (void)arg;
    /* Allow WeChat BLUFI mini-program to receive STA_CONN_SUCCESS before BLE drops */
    vTaskDelay(pdMS_TO_TICKS(1300));
    esp_restart();
}

static void send_wifi_report(esp_blufi_sta_conn_state_t state)
{
    if (!s_ble_connected) {
        return;
    }
    wifi_mode_t mode = WIFI_MODE_STA;
    (void)esp_wifi_get_mode(&mode);
    esp_blufi_extra_info_t info = {0};
    size_t ssid_len = strnlen(s_pending_ssid, sizeof(s_pending_ssid));
    if (ssid_len > 0) {
        info.sta_ssid = (uint8_t *)s_pending_ssid;
        info.sta_ssid_len = (int)ssid_len;
    }
    esp_blufi_send_wifi_conn_report(mode, state, 0, &info);
}

static void send_wifi_scan_list(void)
{
    uint16_t count = BLUFI_AP_LIST_COUNT;
    wifi_ap_record_t records[BLUFI_AP_LIST_COUNT] = {0};
    esp_blufi_ap_record_t list[BLUFI_AP_LIST_COUNT] = {0};
    if (esp_wifi_scan_get_ap_records(&count, records) != ESP_OK) {
        if (s_ble_connected) {
            esp_blufi_send_error_info(ESP_BLUFI_WIFI_SCAN_FAIL);
        }
        return;
    }
    for (uint16_t i = 0; i < count; ++i) {
        list[i].rssi = records[i].rssi;
        memcpy(list[i].ssid, records[i].ssid, sizeof(list[i].ssid));
    }
    if (s_ble_connected) {
        esp_blufi_send_wifi_list(count, list);
    }
}

static void request_wifi_connect(void)
{
    if (s_pending_ssid[0] == '\0') {
        send_wifi_report(ESP_BLUFI_STA_CONN_FAIL);
        notify_state(ECHOBEAN_BLUFI_STATE_WIFI_FAILED, NULL);
        return;
    }
    bool was_connected = s_wifi_got_ip;
    s_wifi_connecting = true;
    s_wifi_got_ip = false;
    notify_state(ECHOBEAN_BLUFI_STATE_WIFI_CONNECTING, s_pending_ssid);

    if (was_connected) {
        s_reconnect_after_disconnect = true;
        if (esp_wifi_disconnect() == ESP_OK) {
            return;
        }
        s_reconnect_after_disconnect = false;
    }

    esp_err_t err = esp_wifi_connect();
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "esp_wifi_connect failed: %s", esp_err_to_name(err));
        s_wifi_connecting = false;
        send_wifi_report(ESP_BLUFI_STA_CONN_FAIL);
        notify_state(ECHOBEAN_BLUFI_STATE_WIFI_FAILED, s_pending_ssid);
    }
}

static void blufi_wifi_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    (void)arg;
    (void)base;
    if (id == WIFI_EVENT_STA_DISCONNECTED) {
        wifi_event_sta_disconnected_t *ev = (wifi_event_sta_disconnected_t *)data;
        ESP_LOGW(TAG, "BLUFI STA disconnected, reason=%u", ev ? (unsigned)ev->reason : 0U);
        if (s_reconnect_after_disconnect) {
            s_reconnect_after_disconnect = false;
            (void)esp_wifi_connect();
            return;
        }
        if (s_wifi_connecting) {
            s_wifi_connecting = false;
            s_wifi_got_ip = false;
            send_wifi_report(ESP_BLUFI_STA_CONN_FAIL);
            notify_state(ECHOBEAN_BLUFI_STATE_WIFI_FAILED, s_pending_ssid);
        }
    } else if (id == WIFI_EVENT_SCAN_DONE) {
        send_wifi_scan_list();
    }
}

static void blufi_ip_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    (void)arg;
    (void)base;
    (void)data;
    if (id != IP_EVENT_STA_GOT_IP) {
        return;
    }

    s_wifi_connecting = false;
    s_wifi_got_ip = true;
    ESP_LOGI(TAG, "BLUFI Wi-Fi connected to \"%s\"! Saving NVS & rebooting...", s_pending_ssid);

    send_wifi_report(ESP_BLUFI_STA_CONN_SUCCESS);

    echobean_prov_config_t next_cfg;
    echobean_blufi_merge_wifi_creds(&s_base_cfg, s_pending_ssid, s_pending_pass, &next_cfg);
    if (echobean_prov_save_config(&next_cfg) == 0) {
        notify_state(ECHOBEAN_BLUFI_STATE_WIFI_CONNECTED, s_pending_ssid);
        if (!s_reboot_scheduled) {
            s_reboot_scheduled = true;
            xTaskCreate(blufi_reboot_task, "eb_blufi_rst", 2048, NULL, 3, NULL);
        }
    } else {
        ESP_LOGE(TAG, "Failed to persist BLUFI credentials to NVS");
        notify_state(ECHOBEAN_BLUFI_STATE_ERROR, "NVS save failed");
    }
}

static void nimble_reset_cb(int reason)
{
    ESP_LOGE(TAG, "NimBLE reset: %d", reason);
    notify_state(ECHOBEAN_BLUFI_STATE_ERROR, "BLE reset");
}

static void nimble_sync_cb(void)
{
    int rc = esp_blufi_profile_init();
    if (rc == 0) {
        s_profile_initialized = true;
    } else {
        ESP_LOGE(TAG, "esp_blufi_profile_init failed: %d", rc);
        notify_state(ECHOBEAN_BLUFI_STATE_ERROR, "BLUFI init");
    }
}

static void nimble_host_task(void *arg)
{
    (void)arg;
    nimble_port_run();
    if (s_host_stopped) {
        xSemaphoreGive(s_host_stopped);
    }
    nimble_port_freertos_deinit();
}

static void blufi_event_cb(esp_blufi_cb_event_t event, esp_blufi_cb_param_t *param)
{
    switch (event) {
    case ESP_BLUFI_EVENT_INIT_FINISH:
        ESP_LOGI(TAG, "BLUFI advertising as %s", ECHOBEAN_BLUFI_DEVICE_NAME);
        esp_blufi_adv_start_with_name(ECHOBEAN_BLUFI_DEVICE_NAME);
        notify_state(ECHOBEAN_BLUFI_STATE_ADVERTISING, ECHOBEAN_BLUFI_DEVICE_NAME);
        break;

    case ESP_BLUFI_EVENT_BLE_CONNECT:
        s_ble_connected = true;
        esp_blufi_adv_stop();
        if (blufi_sec_init() != 0) {
            notify_state(ECHOBEAN_BLUFI_STATE_ERROR, "OOM");
        } else if (!s_wifi_got_ip) {
            notify_state(ECHOBEAN_BLUFI_STATE_BLE_CONNECTED, NULL);
        }
        break;

    case ESP_BLUFI_EVENT_BLE_DISCONNECT:
        s_ble_connected = false;
        blufi_sec_deinit();
        if (s_active && !s_reboot_scheduled) {
            esp_blufi_adv_start_with_name(ECHOBEAN_BLUFI_DEVICE_NAME);
            notify_state(ECHOBEAN_BLUFI_STATE_ADVERTISING, ECHOBEAN_BLUFI_DEVICE_NAME);
        }
        break;

    case ESP_BLUFI_EVENT_SET_WIFI_OPMODE:
        /* Always operate as STA for Echooooo provisioning */
        (void)esp_wifi_set_mode(WIFI_MODE_STA);
        break;

    case ESP_BLUFI_EVENT_RECV_STA_BSSID:
        memcpy(s_sta_config.sta.bssid, param->sta_bssid.bssid, 6);
        s_sta_config.sta.bssid_set = true;
        (void)esp_wifi_set_config(WIFI_IF_STA, &s_sta_config);
        break;

    case ESP_BLUFI_EVENT_RECV_STA_SSID: {
        int slen = param->sta_ssid.ssid_len;
        if (slen <= 0 || slen > 32) {
            esp_blufi_send_error_info(ESP_BLUFI_DATA_FORMAT_ERROR);
            break;
        }
        memset(&s_sta_config, 0, sizeof(s_sta_config));
        memset(s_pending_ssid, 0, sizeof(s_pending_ssid));
        memset(s_pending_pass, 0, sizeof(s_pending_pass));
        s_sta_config.sta.threshold.authmode = WIFI_AUTH_OPEN;
        memcpy(s_sta_config.sta.ssid, param->sta_ssid.ssid, (size_t)slen);
        memcpy(s_pending_ssid, param->sta_ssid.ssid, (size_t)slen);
        s_pending_ssid[slen] = '\0';
        (void)esp_wifi_set_config(WIFI_IF_STA, &s_sta_config);
        break;
    }

    case ESP_BLUFI_EVENT_RECV_STA_PASSWD: {
        int plen = param->sta_passwd.passwd_len;
        if (plen < 0 || plen > 64) {
            esp_blufi_send_error_info(ESP_BLUFI_DATA_FORMAT_ERROR);
            break;
        }
        memset(s_sta_config.sta.password, 0, sizeof(s_sta_config.sta.password));
        memset(s_pending_pass, 0, sizeof(s_pending_pass));
        if (plen > 0) {
            memcpy(s_sta_config.sta.password, param->sta_passwd.passwd, (size_t)plen);
            memcpy(s_pending_pass, param->sta_passwd.passwd, (size_t)plen);
        }
        s_pending_pass[plen] = '\0';
        (void)esp_wifi_set_config(WIFI_IF_STA, &s_sta_config);
        break;
    }

    case ESP_BLUFI_EVENT_REQ_CONNECT_TO_AP:
        request_wifi_connect();
        break;

    case ESP_BLUFI_EVENT_REQ_DISCONNECT_FROM_AP:
        (void)esp_wifi_disconnect();
        break;

    case ESP_BLUFI_EVENT_GET_WIFI_STATUS:
        if (s_wifi_got_ip) {
            send_wifi_report(ESP_BLUFI_STA_CONN_SUCCESS);
        } else if (s_wifi_connecting) {
            send_wifi_report(ESP_BLUFI_STA_CONNECTING);
        } else {
            send_wifi_report(ESP_BLUFI_STA_CONN_FAIL);
        }
        break;

    case ESP_BLUFI_EVENT_GET_WIFI_LIST: {
        wifi_scan_config_t scan_cfg = {0};
        if (esp_wifi_scan_start(&scan_cfg, false) != ESP_OK) {
            esp_blufi_send_error_info(ESP_BLUFI_WIFI_SCAN_FAIL);
        }
        break;
    }

    case ESP_BLUFI_EVENT_RECV_SLAVE_DISCONNECT_BLE:
        esp_blufi_disconnect();
        break;

    case ESP_BLUFI_EVENT_DEAUTHENTICATE_STA:
        (void)esp_wifi_disconnect();
        break;

    case ESP_BLUFI_EVENT_REPORT_ERROR:
        esp_blufi_send_error_info(param->report_error.state);
        break;

    default:
        break;
    }
}

static esp_blufi_callbacks_t s_blufi_cbs = {
    .event_cb = blufi_event_cb,
    .negotiate_data_handler = blufi_negotiate,
    .encrypt_func = blufi_encrypt,
    .decrypt_func = blufi_decrypt,
    .checksum_func = blufi_checksum,
};

int echobean_blufi_start(
    const echobean_prov_config_t *base_cfg,
    echobean_blufi_state_cb_t state_cb,
    void *user_ctx)
{
    if (s_active) {
        return 0;
    }
    if (base_cfg) {
        s_base_cfg = *base_cfg;
    } else {
        memset(&s_base_cfg, 0, sizeof(s_base_cfg));
    }
    s_state_cb = state_cb;
    s_state_user_ctx = user_ctx;
    s_ble_connected = false;
    s_wifi_connecting = false;
    s_wifi_got_ip = false;
    s_reconnect_after_disconnect = false;
    s_reboot_scheduled = false;
    memset(&s_sta_config, 0, sizeof(s_sta_config));
    memset(s_pending_ssid, 0, sizeof(s_pending_ssid));
    memset(s_pending_pass, 0, sizeof(s_pending_pass));

    esp_err_t err = esp_netif_init();
    if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
        return -1;
    }
    err = esp_event_loop_create_default();
    if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
        return -1;
    }

    s_sta_netif = esp_netif_get_handle_from_ifkey("WIFI_STA_DEF");
    if (!s_sta_netif) {
        s_sta_netif = esp_netif_create_default_wifi_sta();
        if (!s_sta_netif) {
            return -1;
        }
    }

    wifi_mode_t cur_mode = WIFI_MODE_NULL;
    if (esp_wifi_get_mode(&cur_mode) == ESP_ERR_WIFI_NOT_INIT) {
        wifi_init_config_t wifi_cfg = WIFI_INIT_CONFIG_DEFAULT();
        err = esp_wifi_init(&wifi_cfg);
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "esp_wifi_init failed: %s", esp_err_to_name(err));
            return -1;
        }
    }

    err = esp_event_handler_instance_register(
        WIFI_EVENT,
        ESP_EVENT_ANY_ID,
        blufi_wifi_event,
        NULL,
        &s_wifi_handler);
    if (err != ESP_OK) {
        goto fail;
    }
    s_wifi_handler_registered = true;

    err = esp_event_handler_instance_register(
        IP_EVENT,
        IP_EVENT_STA_GOT_IP,
        blufi_ip_event,
        NULL,
        &s_ip_handler);
    if (err != ESP_OK) {
        goto fail;
    }
    s_ip_handler_registered = true;

    /* Use RAM storage during BLUFI so stale flash creds don't auto-connect; we save to echobean_cfg NVS */
    (void)esp_wifi_set_storage(WIFI_STORAGE_RAM);
    err = esp_wifi_set_mode(WIFI_MODE_STA);
    if (err != ESP_OK) {
        goto fail;
    }
    err = esp_wifi_start();
    if (err != ESP_OK) {
        goto fail;
    }
    s_wifi_started = true;

    err = esp_blufi_register_callbacks(&s_blufi_cbs);
    if (err != ESP_OK) {
        goto fail;
    }
    err = nimble_port_init();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nimble_port_init failed: %s", esp_err_to_name(err));
        goto fail;
    }
    s_host_initialized = true;

    s_host_stopped = xSemaphoreCreateBinary();
    if (!s_host_stopped) {
        goto fail;
    }

    ble_hs_cfg.reset_cb = nimble_reset_cb;
    ble_hs_cfg.sync_cb = nimble_sync_cb;
    ble_hs_cfg.gatts_register_cb = esp_blufi_gatt_svr_register_cb;

    if (esp_blufi_gatt_svr_init() != 0) {
        goto fail;
    }
    s_gatt_initialized = true;

    if (ble_svc_gap_device_name_set(ECHOBEAN_BLUFI_DEVICE_NAME) != 0) {
        goto fail;
    }

    esp_blufi_btc_init();
    s_btc_initialized = true;

    s_active = true;
    err = esp_nimble_enable(nimble_host_task);
    if (err != ESP_OK) {
        s_active = false;
        goto fail;
    }
    s_host_running = true;
    return 0;

fail:
    echobean_blufi_stop();
    notify_state(ECHOBEAN_BLUFI_STATE_ERROR, "Start failed");
    return -1;
}

void echobean_blufi_stop(void)
{
    s_active = false;
    s_ble_connected = false;
    blufi_sec_deinit();

    if (s_host_initialized) {
        if (s_profile_initialized) {
            esp_blufi_adv_stop();
        }
        if (s_gatt_initialized) {
            esp_blufi_gatt_svr_deinit();
            s_gatt_initialized = false;
        }
        bool host_stopped = !s_host_running;
        if (s_host_running) {
            int rc = nimble_port_stop();
            if (rc == 0 && s_host_stopped) {
                if (xSemaphoreTake(s_host_stopped, pdMS_TO_TICKS(3000)) == pdTRUE) {
                    host_stopped = true;
                }
            }
            s_host_running = false;
        }
        if (host_stopped) {
            (void)nimble_port_deinit();
        }
        if (s_profile_initialized) {
            esp_blufi_profile_deinit();
            s_profile_initialized = false;
        }
        if (s_btc_initialized) {
            esp_blufi_btc_deinit();
            s_btc_initialized = false;
        }
        s_host_initialized = false;
    }

    if (s_host_stopped) {
        vSemaphoreDelete(s_host_stopped);
        s_host_stopped = NULL;
    }

    if (s_wifi_started) {
        (void)esp_wifi_scan_stop();
        (void)esp_wifi_disconnect();
        (void)esp_wifi_stop();
        s_wifi_started = false;
    }

    if (s_ip_handler_registered) {
        (void)esp_event_handler_instance_unregister(IP_EVENT, IP_EVENT_STA_GOT_IP, s_ip_handler);
        s_ip_handler = NULL;
        s_ip_handler_registered = false;
    }
    if (s_wifi_handler_registered) {
        (void)esp_event_handler_instance_unregister(WIFI_EVENT, ESP_EVENT_ANY_ID, s_wifi_handler);
        s_wifi_handler = NULL;
        s_wifi_handler_registered = false;
    }
}

void echobean_blufi_release_bt_mem(void)
{
    esp_err_t err = esp_bt_mem_release(ESP_BT_MODE_BLE);
    if (err == ESP_OK) {
        ESP_LOGI(TAG, "Released BLE controller/host SRAM to heap");
    } else if (err != ESP_ERR_INVALID_STATE) {
        ESP_LOGW(TAG, "esp_bt_mem_release(BLE) returned: %s", esp_err_to_name(err));
    }
}

#else /* Host unit-test stubs */

int echobean_blufi_start(
    const echobean_prov_config_t *base_cfg,
    echobean_blufi_state_cb_t state_cb,
    void *user_ctx)
{
    (void)base_cfg;
    (void)state_cb;
    (void)user_ctx;
    return -1;
}

void echobean_blufi_stop(void) {}
void echobean_blufi_release_bt_mem(void) {}

#endif /* ESP_PLATFORM */
