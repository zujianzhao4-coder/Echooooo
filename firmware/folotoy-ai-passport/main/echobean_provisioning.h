#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ECHOBEAN_PROV_NVS_NAMESPACE     "echobean_cfg"
#define ECHOBEAN_PROV_AP_SSID           "Echooooo-Passport"
#define ECHOBEAN_PROV_AP_IP             "192.168.4.1"
#define ECHOBEAN_PROV_DEFAULT_PORT      8765
#define ECHOBEAN_PROV_BOARD_NAME        "folotoy-ai-passport"
#define ECHOBEAN_PROV_BACKUP_WIFI_COUNT 2
#define ECHOBEAN_PROV_MAX_WIFI_SLOTS    (1 + ECHOBEAN_PROV_BACKUP_WIFI_COUNT)

typedef struct {
    char wifi_ssid[33];
    char wifi_pass[65];
    char wifi_backup_ssid[ECHOBEAN_PROV_BACKUP_WIFI_COUNT][33];
    char wifi_backup_pass[ECHOBEAN_PROV_BACKUP_WIFI_COUNT][65];
    char server_host[96]; /* "" or "auto" (mDNS), LAN IP, or URL (https://..., wss://..., host:port) */
    uint16_t server_port;
    char pairing_token[64];
    char device_name[64];
    char device_id[48];
} echobean_prov_config_t;

/* Pure-C config, multi-Wi-Fi, endpoint URL & HTTP form helpers (host-testable) */
bool echobean_prov_device_id_is_placeholder(const char *device_id);
void echobean_prov_format_mac_device_id(const uint8_t mac[6], char *out, size_t out_size);
void echobean_prov_default_device_id(char *out, size_t out_size);
bool echobean_prov_has_wifi_creds(const echobean_prov_config_t *cfg);
bool echobean_prov_host_is_auto(const echobean_prov_config_t *cfg);
size_t echobean_prov_get_wifi_slots(
    const echobean_prov_config_t *cfg,
    const char *out_ssids[ECHOBEAN_PROV_MAX_WIFI_SLOTS],
    const char *out_passes[ECHOBEAN_PROV_MAX_WIFI_SLOTS]);
bool echobean_prov_parse_endpoint_url(
    const char *raw_host,
    uint16_t default_port,
    char *out_host,
    size_t host_sz,
    uint16_t *out_port,
    bool *out_use_tls);
void echobean_prov_url_decode(const char *src, char *dst, size_t dst_size);
void echobean_prov_html_escape(const char *src, char *dst, size_t dst_size);
bool echobean_prov_parse_form_field(
    const char *body,
    const char *key,
    char *out,
    size_t out_size);

/* Pure-C JSON & USB serial provisioning protocol helpers (host-testable) */
bool echobean_prov_parse_json_string(
    const char *json,
    const char *key,
    char *out,
    size_t out_size);
bool echobean_prov_parse_json_uint16(
    const char *json,
    const char *key,
    uint16_t *out_val);
int echobean_prov_handle_serial_line(
    const char *line,
    const char *device_id,
    const char *firmware_version,
    echobean_prov_config_t *io_cfg,
    bool *out_should_save_reboot,
    char *out_reply,
    size_t reply_size);

/* NVS config persistence */
int echobean_prov_load_config(echobean_prov_config_t *out_cfg);
int echobean_prov_save_config(const echobean_prov_config_t *cfg);

/* Optional callback for UI feedback when Mac probes or provisions over USB */
typedef enum {
    ECHOBEAN_SERIAL_EVT_PROBED = 0,
    ECHOBEAN_SERIAL_EVT_SAVED = 1,
} echobean_serial_event_t;

typedef void (*echobean_serial_event_cb_t)(echobean_serial_event_t evt, void *user_ctx);

void echobean_prov_set_serial_event_cb(echobean_serial_event_cb_t cb, void *user_ctx);

/* USB Serial/JTAG background listener for one-click Mac provisioning (115200 8N1) */
int echobean_prov_start_serial_listener(
    const char *device_id,
    const char *firmware_version,
    const echobean_prov_config_t *initial_cfg);
void echobean_prov_update_serial_identity(
    const char *device_id,
    const echobean_prov_config_t *cfg);

/* SoftAP captive portal (blocks or runs server until user saves and device reboots) */
int echobean_prov_start_softap_portal(const echobean_prov_config_t *current_cfg);

/* mDNS _echobean._tcp.local discovery on Wi-Fi STA */
int echobean_prov_discover_server(
    char *out_host,
    size_t host_size,
    uint16_t *out_port,
    uint32_t timeout_ms);

#ifdef __cplusplus
}
#endif
