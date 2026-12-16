#include "passport_ui.h"

#include <stdio.h>
#include <string.h>

#include "bsp_pins.h"

#ifdef ESP_PLATFORM
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "driver/ledc.h"
#include "driver/spi_master.h"
#include "esp_err.h"
#include "esp_lcd_panel_io.h"
#include "esp_lcd_panel_ops.h"
#include "esp_lcd_panel_vendor.h"
#include "esp_log.h"
#include "esp_lvgl_port.h"
#include "esp_timer.h"
#include "lvgl.h"
#endif

/* ============================================================================
 * Portable Segment Summary Formatter (host-testable)
 * ============================================================================ */

void passport_ui_format_transcript_ascii(
    uint32_t seg_num,
    bool is_highlight,
    const char *transcript,
    char *out,
    size_t out_size)
{
    if (!out || out_size == 0) {
        return;
    }

    const char *tag = is_highlight ? " [STAR]" : "";
    if (!transcript || transcript[0] == '\0') {
        snprintf(out, out_size, "#%lu%s saved", (unsigned long)seg_num, tag);
        return;
    }

    size_t non_ascii = 0;
    size_t utf8_chars = 0;
    char ascii_preview[64];
    size_t aw = 0;
    bool prev_space = true;

    for (size_t i = 0; transcript[i] != '\0'; ++i) {
        unsigned char c = (unsigned char)transcript[i];
        if ((c & 0xC0U) != 0x80U) {
            utf8_chars++;
        }
        if (c >= 0x80U) {
            non_ascii++;
        } else if (c >= 0x20U && c <= 0x7EU) {
            if (c == ' ') {
                if (!prev_space && aw + 1 < sizeof(ascii_preview)) {
                    ascii_preview[aw++] = ' ';
                }
                prev_space = true;
            } else {
                if (aw + 1 < sizeof(ascii_preview)) {
                    ascii_preview[aw++] = (char)c;
                }
                prev_space = false;
            }
        }
    }
    if (aw > 0 && ascii_preview[aw - 1] == ' ') {
        aw--;
    }
    ascii_preview[aw] = '\0';

    if (non_ascii == 0 && aw > 0) {
        snprintf(out, out_size, "#%lu%s %s", (unsigned long)seg_num, tag, ascii_preview);
    } else if (aw >= 4) {
        snprintf(out, out_size, "#%lu%s CN+%s", (unsigned long)seg_num, tag, ascii_preview);
    } else {
        snprintf(
            out,
            out_size,
            "#%lu%s CN (%u chars)",
            (unsigned long)seg_num,
            tag,
            (unsigned)utf8_chars);
    }
}

/* ============================================================================
 * ESP-IDF ST7789P3 + LVGL 9 Ergonomic Hardware UI
 * ============================================================================ */

#ifdef ESP_PLATFORM

static const char *TAG = "passport_ui";

/* Signature Echooooo Dark Acoustic Palette */
#define COLOR_BG_DEEP        0x050812
#define COLOR_CARD_BG        0x0D1526
#define COLOR_SUBCARD_BG     0x0A101E
#define COLOR_WELL_BG        0x070C18
#define COLOR_BORDER         0x1B2840
#define COLOR_KEY_BG         0x141F33
#define COLOR_KEY_BORDER     0x253552

#define COLOR_TEXT_PRIMARY   0xF8FAFC
#define COLOR_TEXT_SOFT      0xCBD5E1
#define COLOR_TEXT_MUTED     0x94A3B8
#define COLOR_TEXT_DIM       0x64748B

#define COLOR_TEAL           0x14B8A6
#define COLOR_TEAL_DARK      0x0D9488
#define COLOR_MINT           0x2DD4BF
#define COLOR_INDIGO         0x6366F1
#define COLOR_BLUE           0x3B82F6
#define COLOR_RED            0xEF4444
#define COLOR_RED_DARK       0xDC2626
#define COLOR_AMBER          0xF59E0B
#define COLOR_AMBER_BG       0x33240B
#define COLOR_TEAL_BG        0x0F2B2E

#define WAVE_BAR_COUNT       5

typedef struct {
    bool initialized;
    lv_display_t *disp;

    /* CJK font with Montserrat symbol fallback */
    lv_font_t cn_font_16;
    bool cn_font_ready;

    /* Root & Top bar */
    lv_obj_t *root;
    lv_obj_t *conn_dot;
    lv_obj_t *lbl_brand;
    lv_obj_t *bat_shell;
    lv_obj_t *bat_fill;
    lv_obj_t *bat_nub;
    lv_obj_t *lbl_battery;

    /* Hero stage card */
    lv_obj_t *hero_card;
    lv_obj_t *badge_pill;
    lv_obj_t *lbl_badge;
    lv_obj_t *lbl_seg_count;

    /* Normal/Recording acoustic stage inside hero card */
    lv_obj_t *wave_box;
    lv_obj_t *wave_bars[WAVE_BAR_COUNT];
    lv_obj_t *lbl_timer;
    lv_obj_t *lbl_hero_prompt;

    /* Setup menu inside hero card (4 selectable options) */
    lv_obj_t *setup_menu_box;
    lv_obj_t *setup_opt_card[4];
    lv_obj_t *lbl_setup_opt[4];

    /* Setup AP guide inside hero card */
    lv_obj_t *setup_box;
    lv_obj_t *lbl_ap_step1;
    lv_obj_t *lbl_ap_ssid;
    lv_obj_t *lbl_ap_step2;
    lv_obj_t *lbl_ap_url;

    /* Context strip */
    lv_obj_t *info_card;
    lv_obj_t *lbl_net_line;
    lv_obj_t *lbl_seg_line;

    /* Bottom ergonomic 3-key dock */
    lv_obj_t *dock_box;
    lv_obj_t *key_up_pill;
    lv_obj_t *lbl_key_up;
    lv_obj_t *key_ok_pill;
    lv_obj_t *lbl_key_ok;
    lv_obj_t *key_dn_pill;
    lv_obj_t *lbl_key_dn;
    lv_obj_t *setup_exit_pill;
    lv_obj_t *lbl_setup_exit;

    /* Runtime UI state */
    bool in_setup_ap;
    bool in_setup_easy;
    passport_setup_option_t setup_opt;
    char blufi_name[36];
    bool mac_connected;
    bool ble_mode;
    bool ble_phone_connected;
    bool ble_audio_subscribed;
    echobean_stream_state_t last_state;
    uint32_t last_chunks;
    size_t offline_pending;
    int last_bat;
    uint8_t smooth_level;
    uint32_t wave_phase;

    int64_t highlight_until_ms;
    int64_t toast_until_ms;
    char saved_seg_line[96];
} passport_ui_ctx_t;

static passport_ui_ctx_t s_ui;

LV_FONT_DECLARE(echooooo_font_16);

static const lv_font_t *ui_cn_font(void)
{
    if (s_ui.cn_font_ready) {
        return &s_ui.cn_font_16;
    }
    return &lv_font_montserrat_14;
}

static void init_ui_fonts(void)
{
    s_ui.cn_font_16 = echooooo_font_16;
    s_ui.cn_font_16.fallback = &lv_font_montserrat_14;
    s_ui.cn_font_ready = true;
}

static void init_backlight_pwm(void)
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
            .duty = 900, /* ~88% initial brightness */
            .hpoint = 0,
        };
        ledc_channel_config(&ch_cfg);
    }
}

void passport_ui_set_brightness(uint8_t percent)
{
    if (percent > 100) {
        percent = 100;
    }
    uint32_t duty = ((uint32_t)percent * 1023U) / 100U;
    ledc_set_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0, duty);
    ledc_update_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0);
}

static void send_st7789p3_vendor_init(esp_lcd_panel_io_handle_t io_handle)
{
    /* Exact FoloToy/ai-passport ST7789P3 panel vendor porch/power/gamma sequence */
    static const struct {
        uint8_t cmd;
        uint8_t data[14];
        uint8_t len;
        uint16_t delay_ms;
    } k_init_cmds[] = {
        {0xB2, {0x05, 0x05, 0x00, 0x33, 0x33}, 5, 0},
        {0xB7, {0x35}, 1, 0},
        {0xBB, {0x21}, 1, 0},
        {0xC0, {0x2C}, 1, 0},
        {0xC2, {0x01}, 1, 0},
        {0xC3, {0x0B}, 1, 0},
        {0xC4, {0x20}, 1, 0},
        {0xC6, {0x0F}, 1, 0},
        {0xD0, {0xA7, 0xA1}, 2, 0},
        {0xD0, {0xA4, 0xA1}, 2, 0},
        {0xD6, {0xA1}, 1, 0},
        {0xE0, {0xD0, 0x04, 0x08, 0x0A, 0x09, 0x05, 0x2D, 0x43, 0x49, 0x09, 0x16, 0x15, 0x26, 0x2B}, 14, 0},
        {0xE1, {0xD0, 0x03, 0x09, 0x0A, 0x0A, 0x06, 0x2E, 0x44, 0x40, 0x3A, 0x15, 0x15, 0x26, 0x2A}, 14, 10},
    };

    for (size_t i = 0; i < sizeof(k_init_cmds) / sizeof(k_init_cmds[0]); ++i) {
        ESP_ERROR_CHECK(esp_lcd_panel_io_tx_param(
            io_handle,
            k_init_cmds[i].cmd,
            k_init_cmds[i].data,
            k_init_cmds[i].len));
        if (k_init_cmds[i].delay_ms > 0) {
            vTaskDelay(pdMS_TO_TICKS(k_init_cmds[i].delay_ms));
        }
    }
}

static void apply_waveform_bars_locked(bool is_recording, uint8_t level_pct, bool is_highlight)
{
    static const int32_t k_idle_heights[WAVE_BAR_COUNT] = {16, 28, 42, 26, 16};
    static const int32_t k_rec_weights[WAVE_BAR_COUNT] = {58, 86, 100, 82, 54};

    for (int i = 0; i < WAVE_BAR_COUNT; ++i) {
        int32_t h = k_idle_heights[i];
        uint32_t col = (i % 2 == 0) ? COLOR_BLUE : COLOR_TEAL;

        if (is_recording) {
            int32_t wave_jitter = (int32_t)((s_ui.wave_phase + (uint32_t)(i * 3)) % 5U) * 2 - 4;
            int32_t scaled = 10 + (((int32_t)level_pct * k_rec_weights[i] * 38) / 10000) + wave_jitter;
            if (scaled < 8) {
                scaled = 8;
            } else if (scaled > 48) {
                scaled = 48;
            }
            h = scaled;
            if (is_highlight) {
                col = COLOR_AMBER;
            } else if (level_pct > 65U && (i == 1 || i == 2 || i == 3)) {
                col = COLOR_RED;
            } else {
                col = (i % 2 == 0) ? COLOR_MINT : COLOR_TEAL;
            }
        }

        lv_obj_set_height(s_ui.wave_bars[i], h);
        lv_obj_set_y(s_ui.wave_bars[i], (52 - h) / 2);
        lv_obj_set_style_bg_color(s_ui.wave_bars[i], lv_color_hex(col), 0);
    }
}

static void apply_dock_mode_locked(bool in_setup_ap_only, bool in_setup_menu, bool is_recording)
{
    if (in_setup_ap_only) {
        lv_obj_add_flag(s_ui.key_up_pill, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.key_ok_pill, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.key_dn_pill, LV_OBJ_FLAG_HIDDEN);
        lv_obj_remove_flag(s_ui.setup_exit_pill, LV_OBJ_FLAG_HIDDEN);
        return;
    }

    lv_obj_remove_flag(s_ui.key_up_pill, LV_OBJ_FLAG_HIDDEN);
    lv_obj_remove_flag(s_ui.key_ok_pill, LV_OBJ_FLAG_HIDDEN);
    lv_obj_remove_flag(s_ui.key_dn_pill, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(s_ui.setup_exit_pill, LV_OBJ_FLAG_HIDDEN);

    if (in_setup_menu) {
        lv_label_set_text(s_ui.lbl_key_up, "UP 上项");
        lv_obj_set_style_bg_color(s_ui.key_up_pill, lv_color_hex(COLOR_KEY_BG), 0);
        lv_obj_set_style_border_color(s_ui.key_up_pill, lv_color_hex(COLOR_KEY_BORDER), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_up, lv_color_hex(COLOR_TEXT_SOFT), 0);

        lv_label_set_text(s_ui.lbl_key_ok, "OK 确认");
        lv_obj_set_style_bg_color(s_ui.key_ok_pill, lv_color_hex(COLOR_TEAL_DARK), 0);
        lv_obj_set_style_border_color(s_ui.key_ok_pill, lv_color_hex(COLOR_MINT), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_ok, lv_color_hex(COLOR_BG_DEEP), 0);

        lv_label_set_text(s_ui.lbl_key_dn, "DN 下项");
        lv_obj_set_style_bg_color(s_ui.key_dn_pill, lv_color_hex(COLOR_KEY_BG), 0);
        lv_obj_set_style_border_color(s_ui.key_dn_pill, lv_color_hex(COLOR_KEY_BORDER), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_dn, lv_color_hex(COLOR_TEXT_SOFT), 0);
        return;
    }

    if (is_recording) {
        lv_label_set_text(s_ui.lbl_key_up, "UP 重点");
        lv_obj_set_style_bg_color(s_ui.key_up_pill, lv_color_hex(COLOR_AMBER_BG), 0);
        lv_obj_set_style_border_color(s_ui.key_up_pill, lv_color_hex(COLOR_AMBER), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_up, lv_color_hex(COLOR_AMBER), 0);

        lv_label_set_text(s_ui.lbl_key_ok, "OK 停止");
        lv_obj_set_style_bg_color(s_ui.key_ok_pill, lv_color_hex(COLOR_RED_DARK), 0);
        lv_obj_set_style_border_color(s_ui.key_ok_pill, lv_color_hex(COLOR_RED), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_ok, lv_color_hex(COLOR_TEXT_PRIMARY), 0);

        lv_label_set_text(s_ui.lbl_key_dn, "DN 提交");
        lv_obj_set_style_bg_color(s_ui.key_dn_pill, lv_color_hex(COLOR_TEAL_BG), 0);
        lv_obj_set_style_border_color(s_ui.key_dn_pill, lv_color_hex(COLOR_TEAL), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_dn, lv_color_hex(COLOR_MINT), 0);
    } else {
        lv_label_set_text(s_ui.lbl_key_up, "UP 亮度");
        lv_obj_set_style_bg_color(s_ui.key_up_pill, lv_color_hex(COLOR_KEY_BG), 0);
        lv_obj_set_style_border_color(s_ui.key_up_pill, lv_color_hex(COLOR_KEY_BORDER), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_up, lv_color_hex(COLOR_TEXT_SOFT), 0);

        lv_label_set_text(s_ui.lbl_key_ok, "OK 录音");
        lv_obj_set_style_bg_color(s_ui.key_ok_pill, lv_color_hex(COLOR_TEAL_DARK), 0);
        lv_obj_set_style_border_color(s_ui.key_ok_pill, lv_color_hex(COLOR_MINT), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_ok, lv_color_hex(COLOR_BG_DEEP), 0);

        lv_label_set_text(s_ui.lbl_key_dn, "DN 配网");
        lv_obj_set_style_bg_color(s_ui.key_dn_pill, lv_color_hex(COLOR_KEY_BG), 0);
        lv_obj_set_style_border_color(s_ui.key_dn_pill, lv_color_hex(COLOR_KEY_BORDER), 0);
        lv_obj_set_style_text_color(s_ui.lbl_key_dn, lv_color_hex(COLOR_TEXT_SOFT), 0);
    }
}

static void apply_battery_locked(int battery_pct)
{
    if (battery_pct < 0 || battery_pct > 100) {
        lv_label_set_text(s_ui.lbl_battery, "--%");
        lv_obj_set_width(s_ui.bat_fill, 2);
        lv_obj_set_style_bg_color(s_ui.bat_fill, lv_color_hex(COLOR_TEXT_DIM), 0);
        lv_obj_set_style_text_color(s_ui.lbl_battery, lv_color_hex(COLOR_TEXT_MUTED), 0);
        return;
    }

    char buf[12];
    snprintf(buf, sizeof(buf), "%d%%", battery_pct);
    lv_label_set_text(s_ui.lbl_battery, buf);

    int32_t fill_w = (battery_pct * 18) / 100;
    if (battery_pct > 0 && fill_w < 2) {
        fill_w = 2;
    }
    lv_obj_set_width(s_ui.bat_fill, fill_w);

    uint32_t col = COLOR_TEAL;
    if (battery_pct < 15) {
        col = COLOR_RED;
    } else if (battery_pct < 35) {
        col = COLOR_AMBER;
    }
    lv_obj_set_style_bg_color(s_ui.bat_fill, lv_color_hex(col), 0);
    lv_obj_set_style_text_color(s_ui.lbl_battery, lv_color_hex(col), 0);
}

static void make_single_line(lv_obj_t *lbl, int32_t width, int32_t height)
{
    lv_label_set_long_mode(lbl, LV_LABEL_LONG_DOT);
    lv_obj_set_size(lbl, width, height);
}

static void apply_setup_selection_locked(passport_setup_option_t opt)
{
    static const char *k_opt_labels[4] = {
        "USB 直连 Mac 配网",
        "微信蓝牙配网",
        "手机热点配网",
        "蓝牙直连手机 (外出)",
    };

    if ((int)opt < 0 || (int)opt > 3) {
        opt = PASSPORT_SETUP_OPT_USB;
    }
    s_ui.setup_opt = opt;

    for (int i = 0; i < 4; ++i) {
        bool selected = (i == (int)opt);
        char line[56];
        if (selected) {
            snprintf(line, sizeof(line), LV_SYMBOL_RIGHT " %s", k_opt_labels[i]);
            lv_obj_set_style_bg_color(s_ui.setup_opt_card[i], lv_color_hex(COLOR_TEAL_BG), 0);
            lv_obj_set_style_border_color(s_ui.setup_opt_card[i], lv_color_hex(COLOR_MINT), 0);
            lv_obj_set_style_border_width(s_ui.setup_opt_card[i], 2, 0);
            lv_obj_set_style_text_color(s_ui.lbl_setup_opt[i], lv_color_hex(COLOR_TEXT_PRIMARY), 0);
        } else {
            snprintf(line, sizeof(line), "%d. %s", i + 1, k_opt_labels[i]);
            lv_obj_set_style_bg_color(s_ui.setup_opt_card[i], lv_color_hex(COLOR_WELL_BG), 0);
            lv_obj_set_style_border_color(s_ui.setup_opt_card[i], lv_color_hex(COLOR_BORDER), 0);
            lv_obj_set_style_border_width(s_ui.setup_opt_card[i], 1, 0);
            lv_obj_set_style_text_color(s_ui.lbl_setup_opt[i], lv_color_hex(COLOR_TEXT_MUTED), 0);
        }
        lv_label_set_text(s_ui.lbl_setup_opt[i], line);
    }

    if (opt == PASSPORT_SETUP_OPT_USB) {
        lv_label_set_text(s_ui.lbl_net_line, LV_SYMBOL_USB " 插线直连 Mac");
        lv_obj_set_style_text_color(s_ui.lbl_net_line, lv_color_hex(COLOR_MINT), 0);
        lv_label_set_text(s_ui.lbl_seg_line, "打开 Echooooo 一键配对");
        lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_TEXT_SOFT), 0);
    } else if (opt == PASSPORT_SETUP_OPT_BLUFI) {
        char bt_line[48];
        snprintf(
            bt_line,
            sizeof(bt_line),
            LV_SYMBOL_BLUETOOTH " %s",
            s_ui.blufi_name[0] ? s_ui.blufi_name : ECHOBEAN_BLUFI_DEVICE_NAME);
        lv_label_set_text(s_ui.lbl_net_line, bt_line);
        lv_obj_set_style_text_color(s_ui.lbl_net_line, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
        lv_label_set_text(s_ui.lbl_seg_line, "微信搜: 蓝牙配网-FoloToy");
        lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_TEXT_SOFT), 0);
    } else if (opt == PASSPORT_SETUP_OPT_SOFTAP) {
        lv_label_set_text(s_ui.lbl_net_line, LV_SYMBOL_WIFI " 热点 Echooooo-Passport");
        lv_obj_set_style_text_color(s_ui.lbl_net_line, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
        lv_label_set_text(s_ui.lbl_seg_line, "按 OK 开启热点 192.168.4.1");
        lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_AMBER), 0);
    } else {
        lv_label_set_text(s_ui.lbl_net_line, LV_SYMBOL_BLUETOOTH " Echooooo-Passport");
        lv_obj_set_style_text_color(s_ui.lbl_net_line, lv_color_hex(COLOR_BLUE), 0);
        lv_label_set_text(s_ui.lbl_seg_line, "按 OK 进入手机蓝牙随身模式");
        lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_MINT), 0);
    }
}

static lv_obj_t *make_dock_pill(lv_obj_t *parent, int32_t x, int32_t w, lv_obj_t **out_label)
{
    lv_obj_t *pill = lv_obj_create(parent);
    lv_obj_set_size(pill, w, 36);
    lv_obj_set_pos(pill, x, 2);
    lv_obj_set_style_radius(pill, 11, 0);
    lv_obj_set_style_bg_color(pill, lv_color_hex(COLOR_KEY_BG), 0);
    lv_obj_set_style_bg_opa(pill, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(pill, lv_color_hex(COLOR_KEY_BORDER), 0);
    lv_obj_set_style_border_width(pill, 1, 0);
    lv_obj_set_style_pad_all(pill, 0, 0);
    lv_obj_remove_flag(pill, LV_OBJ_FLAG_SCROLLABLE);

    lv_obj_t *lbl = lv_label_create(pill);
    lv_obj_set_style_text_font(lbl, ui_cn_font(), 0);
    lv_obj_set_style_text_color(lbl, lv_color_hex(COLOR_TEXT_SOFT), 0);
    lv_obj_center(lbl);
    *out_label = lbl;
    return pill;
}

static void build_lvgl_widgets(void)
{
    const lv_font_t *cn_font = ui_cn_font();

    lv_obj_t *scr = lv_screen_active();
    lv_obj_set_style_bg_color(scr, lv_color_hex(COLOR_BG_DEEP), 0);
    lv_obj_set_style_bg_opa(scr, LV_OPA_COVER, 0);
    lv_obj_remove_flag(scr, LV_OBJ_FLAG_SCROLLABLE);

    /* Safe canvas inside 30px rounded bezel (208x284 centered on 240x320) */
    s_ui.root = lv_obj_create(scr);
    lv_obj_set_size(s_ui.root, 208, 284);
    lv_obj_set_pos(s_ui.root, 16, 18);
    lv_obj_set_style_bg_opa(s_ui.root, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(s_ui.root, 0, 0);
    lv_obj_set_style_pad_all(s_ui.root, 0, 0);
    lv_obj_remove_flag(s_ui.root, LV_OBJ_FLAG_SCROLLABLE);

    /* ---- Row 1: Top Telemetry Bar (y=0..24) ---- */
    s_ui.conn_dot = lv_obj_create(s_ui.root);
    lv_obj_set_size(s_ui.conn_dot, 8, 8);
    lv_obj_set_pos(s_ui.conn_dot, 6, 8);
    lv_obj_set_style_radius(s_ui.conn_dot, 4, 0);
    lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_AMBER), 0);
    lv_obj_set_style_bg_opa(s_ui.conn_dot, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(s_ui.conn_dot, 0, 0);

    s_ui.lbl_brand = lv_label_create(s_ui.root);
    lv_label_set_text(s_ui.lbl_brand, "Echooooo");
    lv_obj_set_style_text_font(s_ui.lbl_brand, &lv_font_montserrat_20, 0);
    lv_obj_set_style_text_color(s_ui.lbl_brand, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
    lv_obj_set_pos(s_ui.lbl_brand, 19, 1);

    /* Graphical Battery Icon + Percentage */
    s_ui.lbl_battery = lv_label_create(s_ui.root);
    lv_label_set_text(s_ui.lbl_battery, "--%");
    lv_obj_set_style_text_font(s_ui.lbl_battery, &lv_font_montserrat_14, 0);
    lv_obj_set_style_text_color(s_ui.lbl_battery, lv_color_hex(COLOR_TEXT_MUTED), 0);
    lv_obj_align(s_ui.lbl_battery, LV_ALIGN_TOP_RIGHT, -32, 4);

    s_ui.bat_shell = lv_obj_create(s_ui.root);
    lv_obj_set_size(s_ui.bat_shell, 22, 12);
    lv_obj_align(s_ui.bat_shell, LV_ALIGN_TOP_RIGHT, -6, 6);
    lv_obj_set_style_radius(s_ui.bat_shell, 3, 0);
    lv_obj_set_style_bg_opa(s_ui.bat_shell, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_color(s_ui.bat_shell, lv_color_hex(COLOR_TEXT_DIM), 0);
    lv_obj_set_style_border_width(s_ui.bat_shell, 1, 0);
    lv_obj_set_style_pad_all(s_ui.bat_shell, 1, 0);
    lv_obj_remove_flag(s_ui.bat_shell, LV_OBJ_FLAG_SCROLLABLE);

    s_ui.bat_fill = lv_obj_create(s_ui.bat_shell);
    lv_obj_set_size(s_ui.bat_fill, 14, 8);
    lv_obj_set_pos(s_ui.bat_fill, 0, 0);
    lv_obj_set_style_radius(s_ui.bat_fill, 2, 0);
    lv_obj_set_style_bg_color(s_ui.bat_fill, lv_color_hex(COLOR_TEAL), 0);
    lv_obj_set_style_bg_opa(s_ui.bat_fill, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(s_ui.bat_fill, 0, 0);

    s_ui.bat_nub = lv_obj_create(s_ui.root);
    lv_obj_set_size(s_ui.bat_nub, 2, 6);
    lv_obj_align(s_ui.bat_nub, LV_ALIGN_TOP_RIGHT, -3, 9);
    lv_obj_set_style_radius(s_ui.bat_nub, 1, 0);
    lv_obj_set_style_bg_color(s_ui.bat_nub, lv_color_hex(COLOR_TEXT_DIM), 0);
    lv_obj_set_style_bg_opa(s_ui.bat_nub, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(s_ui.bat_nub, 0, 0);

    /* ---- Row 2: Hero Stage Card (y=28..178, h=150) ---- */
    s_ui.hero_card = lv_obj_create(s_ui.root);
    lv_obj_set_size(s_ui.hero_card, 208, 150);
    lv_obj_set_pos(s_ui.hero_card, 0, 28);
    lv_obj_set_style_radius(s_ui.hero_card, 18, 0);
    lv_obj_set_style_bg_color(s_ui.hero_card, lv_color_hex(COLOR_CARD_BG), 0);
    lv_obj_set_style_bg_opa(s_ui.hero_card, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(s_ui.hero_card, lv_color_hex(COLOR_BORDER), 0);
    lv_obj_set_style_border_width(s_ui.hero_card, 2, 0);
    lv_obj_set_style_pad_all(s_ui.hero_card, 10, 0);
    lv_obj_remove_flag(s_ui.hero_card, LV_OBJ_FLAG_SCROLLABLE);

    s_ui.badge_pill = lv_obj_create(s_ui.hero_card);
    lv_obj_set_size(s_ui.badge_pill, LV_SIZE_CONTENT, 24);
    lv_obj_set_pos(s_ui.badge_pill, 0, 0);
    lv_obj_set_style_radius(s_ui.badge_pill, 12, 0);
    lv_obj_set_style_bg_color(s_ui.badge_pill, lv_color_hex(COLOR_TEAL), 0);
    lv_obj_set_style_bg_opa(s_ui.badge_pill, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(s_ui.badge_pill, 0, 0);
    lv_obj_set_style_pad_hor(s_ui.badge_pill, 10, 0);
    lv_obj_set_style_pad_ver(s_ui.badge_pill, 2, 0);
    lv_obj_remove_flag(s_ui.badge_pill, LV_OBJ_FLAG_SCROLLABLE);

    s_ui.lbl_badge = lv_label_create(s_ui.badge_pill);
    lv_label_set_text(s_ui.lbl_badge, "启动中");
    lv_obj_set_style_text_font(s_ui.lbl_badge, cn_font, 0);
    lv_obj_set_style_text_color(s_ui.lbl_badge, lv_color_hex(COLOR_BG_DEEP), 0);
    lv_obj_center(s_ui.lbl_badge);

    s_ui.lbl_seg_count = lv_label_create(s_ui.hero_card);
    lv_label_set_text(s_ui.lbl_seg_count, "已存 0 段");
    lv_obj_set_style_text_font(s_ui.lbl_seg_count, cn_font, 0);
    lv_obj_set_style_text_color(s_ui.lbl_seg_count, lv_color_hex(COLOR_TEXT_MUTED), 0);
    lv_obj_align(s_ui.lbl_seg_count, LV_ALIGN_TOP_RIGHT, 0, 3);

    /* Acoustic Waveform Well (centered inside hero card) */
    s_ui.wave_box = lv_obj_create(s_ui.hero_card);
    lv_obj_set_size(s_ui.wave_box, 180, 56);
    lv_obj_set_pos(s_ui.wave_box, 0, 32);
    lv_obj_set_style_radius(s_ui.wave_box, 14, 0);
    lv_obj_set_style_bg_color(s_ui.wave_box, lv_color_hex(COLOR_WELL_BG), 0);
    lv_obj_set_style_bg_opa(s_ui.wave_box, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(s_ui.wave_box, 0, 0);
    lv_obj_set_style_pad_all(s_ui.wave_box, 0, 0);
    lv_obj_remove_flag(s_ui.wave_box, LV_OBJ_FLAG_SCROLLABLE);

    /* 5 centered acoustic bars: bar_w=14, gap=12 => total=118px, start_x=31 */
    for (int i = 0; i < WAVE_BAR_COUNT; ++i) {
        lv_obj_t *bar = lv_obj_create(s_ui.wave_box);
        lv_obj_set_size(bar, 14, 24);
        lv_obj_set_pos(bar, 31 + i * 26, 16);
        lv_obj_set_style_radius(bar, 7, 0);
        lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, 0);
        lv_obj_set_style_border_width(bar, 0, 0);
        s_ui.wave_bars[i] = bar;
    }
    apply_waveform_bars_locked(false, 0, false);

    /* Large Recording Timer (shown during recording) */
    s_ui.lbl_timer = lv_label_create(s_ui.hero_card);
    lv_label_set_text(s_ui.lbl_timer, "00:00");
    lv_obj_set_style_text_font(s_ui.lbl_timer, &lv_font_montserrat_28, 0);
    lv_obj_set_style_text_color(s_ui.lbl_timer, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
    lv_obj_align(s_ui.lbl_timer, LV_ALIGN_BOTTOM_MID, 0, -2);
    lv_obj_add_flag(s_ui.lbl_timer, LV_OBJ_FLAG_HIDDEN);

    /* Idle / Status Prompt (shown when not recording) */
    s_ui.lbl_hero_prompt = lv_label_create(s_ui.hero_card);
    lv_label_set_text(s_ui.lbl_hero_prompt, "按 OK 开始录音");
    lv_obj_set_style_text_font(s_ui.lbl_hero_prompt, cn_font, 0);
    lv_obj_set_style_text_color(s_ui.lbl_hero_prompt, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
    lv_obj_align(s_ui.lbl_hero_prompt, LV_ALIGN_BOTTOM_MID, 0, -8);

    /* Setup Interactive Menu Box (4 selectable options, zero overlap: 4x22 + 3x2 = 94px <= 96px) */
    s_ui.setup_menu_box = lv_obj_create(s_ui.hero_card);
    lv_obj_set_size(s_ui.setup_menu_box, 184, 96);
    lv_obj_set_pos(s_ui.setup_menu_box, 0, 29);
    lv_obj_set_style_bg_opa(s_ui.setup_menu_box, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(s_ui.setup_menu_box, 0, 0);
    lv_obj_set_style_pad_all(s_ui.setup_menu_box, 0, 0);
    lv_obj_remove_flag(s_ui.setup_menu_box, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(s_ui.setup_menu_box, LV_OBJ_FLAG_HIDDEN);

    for (int i = 0; i < 4; ++i) {
        lv_obj_t *card = lv_obj_create(s_ui.setup_menu_box);
        lv_obj_set_size(card, 184, 22);
        lv_obj_set_pos(card, 0, i * 24);
        lv_obj_set_style_radius(card, 7, 0);
        lv_obj_set_style_bg_color(card, lv_color_hex(COLOR_WELL_BG), 0);
        lv_obj_set_style_bg_opa(card, LV_OPA_COVER, 0);
        lv_obj_set_style_border_color(card, lv_color_hex(COLOR_BORDER), 0);
        lv_obj_set_style_border_width(card, 1, 0);
        lv_obj_set_style_pad_hor(card, 6, 0);
        lv_obj_set_style_pad_ver(card, 0, 0);
        lv_obj_remove_flag(card, LV_OBJ_FLAG_SCROLLABLE);

        lv_obj_t *lbl = lv_label_create(card);
        lv_obj_set_style_text_font(lbl, cn_font, 0);
        lv_obj_set_style_text_color(lbl, lv_color_hex(COLOR_TEXT_SOFT), 0);
        make_single_line(lbl, 168, 18);
        lv_obj_align(lbl, LV_ALIGN_LEFT_MID, 0, 0);

        s_ui.setup_opt_card[i] = card;
        s_ui.lbl_setup_opt[i] = lbl;
    }

    /* Setup AP Detail Box (SoftAP fallback mode) */
    s_ui.setup_box = lv_obj_create(s_ui.hero_card);
    lv_obj_set_size(s_ui.setup_box, 184, 96);
    lv_obj_set_pos(s_ui.setup_box, 0, 29);
    lv_obj_set_style_bg_opa(s_ui.setup_box, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(s_ui.setup_box, 0, 0);
    lv_obj_set_style_pad_all(s_ui.setup_box, 0, 0);
    lv_obj_remove_flag(s_ui.setup_box, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(s_ui.setup_box, LV_OBJ_FLAG_HIDDEN);

    s_ui.lbl_ap_step1 = lv_label_create(s_ui.setup_box);
    lv_label_set_text(s_ui.lbl_ap_step1, "1. 手机连热点");
    make_single_line(s_ui.lbl_ap_step1, 184, 20);
    lv_obj_set_style_text_font(s_ui.lbl_ap_step1, cn_font, 0);
    lv_obj_set_style_text_color(s_ui.lbl_ap_step1, lv_color_hex(COLOR_TEXT_MUTED), 0);
    lv_obj_set_pos(s_ui.lbl_ap_step1, 0, 1);

    s_ui.lbl_ap_ssid = lv_label_create(s_ui.setup_box);
    lv_label_set_text(s_ui.lbl_ap_ssid, "Echooooo-Passport");
    make_single_line(s_ui.lbl_ap_ssid, 184, 20);
    lv_obj_set_style_text_font(s_ui.lbl_ap_ssid, &lv_font_montserrat_14, 0);
    lv_obj_set_style_text_color(s_ui.lbl_ap_ssid, lv_color_hex(COLOR_MINT), 0);
    lv_obj_set_pos(s_ui.lbl_ap_ssid, 0, 23);

    s_ui.lbl_ap_step2 = lv_label_create(s_ui.setup_box);
    lv_label_set_text(s_ui.lbl_ap_step2, "2. 浏览器打开");
    make_single_line(s_ui.lbl_ap_step2, 184, 20);
    lv_obj_set_style_text_font(s_ui.lbl_ap_step2, cn_font, 0);
    lv_obj_set_style_text_color(s_ui.lbl_ap_step2, lv_color_hex(COLOR_TEXT_MUTED), 0);
    lv_obj_set_pos(s_ui.lbl_ap_step2, 0, 49);

    s_ui.lbl_ap_url = lv_label_create(s_ui.setup_box);
    lv_label_set_text(s_ui.lbl_ap_url, "http://192.168.4.1");
    make_single_line(s_ui.lbl_ap_url, 184, 20);
    lv_obj_set_style_text_font(s_ui.lbl_ap_url, &lv_font_montserrat_14, 0);
    lv_obj_set_style_text_color(s_ui.lbl_ap_url, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
    lv_obj_set_pos(s_ui.lbl_ap_url, 0, 71);

    /* ---- Row 3: Context & Segment Info Strip (y=184..234, h=50, 2x20px single-line rows) ---- */
    s_ui.info_card = lv_obj_create(s_ui.root);
    lv_obj_set_size(s_ui.info_card, 208, 50);
    lv_obj_set_pos(s_ui.info_card, 0, 184);
    lv_obj_set_style_radius(s_ui.info_card, 13, 0);
    lv_obj_set_style_bg_color(s_ui.info_card, lv_color_hex(COLOR_SUBCARD_BG), 0);
    lv_obj_set_style_bg_opa(s_ui.info_card, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(s_ui.info_card, lv_color_hex(COLOR_BORDER), 0);
    lv_obj_set_style_border_width(s_ui.info_card, 1, 0);
    lv_obj_set_style_pad_hor(s_ui.info_card, 10, 0);
    lv_obj_set_style_pad_ver(s_ui.info_card, 4, 0);
    lv_obj_remove_flag(s_ui.info_card, LV_OBJ_FLAG_SCROLLABLE);

    s_ui.lbl_net_line = lv_label_create(s_ui.info_card);
    lv_label_set_text(s_ui.lbl_net_line, LV_SYMBOL_WIFI " 正在连接网络...");
    make_single_line(s_ui.lbl_net_line, 186, 20);
    lv_obj_set_style_text_font(s_ui.lbl_net_line, cn_font, 0);
    lv_obj_set_style_text_color(s_ui.lbl_net_line, lv_color_hex(COLOR_TEXT_SOFT), 0);
    lv_obj_set_pos(s_ui.lbl_net_line, 0, 0);

    snprintf(s_ui.saved_seg_line, sizeof(s_ui.saved_seg_line), "长按 DN 进入 Wi-Fi 配网");
    s_ui.lbl_seg_line = lv_label_create(s_ui.info_card);
    lv_label_set_text(s_ui.lbl_seg_line, s_ui.saved_seg_line);
    make_single_line(s_ui.lbl_seg_line, 186, 20);
    lv_obj_set_style_text_font(s_ui.lbl_seg_line, cn_font, 0);
    lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_TEXT_MUTED), 0);
    lv_obj_set_pos(s_ui.lbl_seg_line, 0, 20);

    /* ---- Row 4: Ergonomic 3-Key Tactile Dock (y=240..280, h=40) ---- */
    s_ui.dock_box = lv_obj_create(s_ui.root);
    lv_obj_set_size(s_ui.dock_box, 208, 40);
    lv_obj_set_pos(s_ui.dock_box, 0, 240);
    lv_obj_set_style_bg_opa(s_ui.dock_box, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(s_ui.dock_box, 0, 0);
    lv_obj_set_style_pad_all(s_ui.dock_box, 0, 0);
    lv_obj_remove_flag(s_ui.dock_box, LV_OBJ_FLAG_SCROLLABLE);

    /* Inset 4px each side to clear bottom 30px rounded bezel cleanly: 3 x 64px + 2 x 4px = 200px */
    s_ui.key_up_pill = make_dock_pill(s_ui.dock_box, 4, 64, &s_ui.lbl_key_up);
    s_ui.key_ok_pill = make_dock_pill(s_ui.dock_box, 72, 64, &s_ui.lbl_key_ok);
    s_ui.key_dn_pill = make_dock_pill(s_ui.dock_box, 140, 64, &s_ui.lbl_key_dn);

    /* Generous horizontal margin & short label so text never hugs pill borders */
    s_ui.setup_exit_pill = make_dock_pill(s_ui.dock_box, 10, 188, &s_ui.lbl_setup_exit);
    lv_obj_set_style_pad_hor(s_ui.setup_exit_pill, 12, 0);
    lv_label_set_text(s_ui.lbl_setup_exit, "长按 DN 热点配网");
    lv_obj_add_flag(s_ui.setup_exit_pill, LV_OBJ_FLAG_HIDDEN);

    apply_dock_mode_locked(false, false, false);
}

int passport_ui_init(void)
{
    if (s_ui.initialized) {
        return 0;
    }

    init_backlight_pwm();

    spi_bus_config_t bus_cfg = {
        .mosi_io_num = FOLOTOY_LCD_MOSI_GPIO,
        .miso_io_num = -1,
        .sclk_io_num = FOLOTOY_LCD_SCLK_GPIO,
        .quadwp_io_num = -1,
        .quadhd_io_num = -1,
        .max_transfer_sz = FOLOTOY_LCD_WIDTH * 20 * sizeof(uint16_t),
    };
    ESP_ERROR_CHECK(spi_bus_initialize((spi_host_device_t)FOLOTOY_LCD_SPI_HOST, &bus_cfg, SPI_DMA_CH_AUTO));

    esp_lcd_panel_io_handle_t io_handle = NULL;
    esp_lcd_panel_io_spi_config_t io_cfg = {
        .dc_gpio_num = FOLOTOY_LCD_DC_GPIO,
        .cs_gpio_num = FOLOTOY_LCD_CS_GPIO,
        .pclk_hz = FOLOTOY_LCD_PCLK_HZ,
        .lcd_cmd_bits = 8,
        .lcd_param_bits = 8,
        .spi_mode = FOLOTOY_LCD_SPI_MODE,
        .trans_queue_depth = 10,
    };
    ESP_ERROR_CHECK(esp_lcd_new_panel_io_spi((esp_lcd_spi_bus_handle_t)FOLOTOY_LCD_SPI_HOST, &io_cfg, &io_handle));

    esp_lcd_panel_handle_t panel_handle = NULL;
    esp_lcd_panel_dev_config_t panel_cfg = {
        .reset_gpio_num = FOLOTOY_LCD_RST_GPIO,
        .rgb_ele_order = LCD_RGB_ELEMENT_ORDER_RGB,
        .bits_per_pixel = 16,
    };
    ESP_ERROR_CHECK(esp_lcd_new_panel_st7789(io_handle, &panel_cfg, &panel_handle));
    ESP_ERROR_CHECK(esp_lcd_panel_reset(panel_handle));
    ESP_ERROR_CHECK(esp_lcd_panel_init(panel_handle));
    send_st7789p3_vendor_init(io_handle);
    ESP_ERROR_CHECK(esp_lcd_panel_invert_color(panel_handle, FOLOTOY_LCD_INVERT_COLOR != 0));
    ESP_ERROR_CHECK(esp_lcd_panel_mirror(panel_handle, false, false));
    ESP_ERROR_CHECK(esp_lcd_panel_set_gap(panel_handle, 0, 0));
    ESP_ERROR_CHECK(esp_lcd_panel_disp_on_off(panel_handle, true));

    lvgl_port_cfg_t lvgl_cfg = ESP_LVGL_PORT_INIT_CONFIG();
    lvgl_cfg.task_stack = 8192;
    lvgl_cfg.task_priority = 4;
    lvgl_cfg.timer_period_ms = 20;
    ESP_ERROR_CHECK(lvgl_port_init(&lvgl_cfg));

    const lvgl_port_display_cfg_t disp_cfg = {
        .io_handle = io_handle,
        .panel_handle = panel_handle,
        .buffer_size = FOLOTOY_LCD_WIDTH * 20,
        .double_buffer = false,
        .hres = FOLOTOY_LCD_WIDTH,
        .vres = FOLOTOY_LCD_HEIGHT,
        .monochrome = false,
        .color_format = LV_COLOR_FORMAT_RGB565,
        .rotation = {
            .swap_xy = false,
            .mirror_x = false,
            .mirror_y = false,
        },
        .flags = {
            .buff_dma = true,
            .swap_bytes = true,
        },
    };
    s_ui.disp = lvgl_port_add_disp(&disp_cfg);
    if (!s_ui.disp) {
        ESP_LOGE(TAG, "lvgl_port_add_disp failed");
        return -1;
    }

    s_ui.last_bat = -1;
    if (lvgl_port_lock(0)) {
        init_ui_fonts();
        build_lvgl_widgets();
        lvgl_port_unlock();
    }

    s_ui.initialized = true;
    ESP_LOGI(TAG, "ST7789P3 240x320 ergonomic LVGL UI ready");
    return 0;
}

void passport_ui_set_battery(int battery_pct)
{
    if (!s_ui.initialized) {
        return;
    }
    s_ui.last_bat = battery_pct;
    if (lvgl_port_lock(0)) {
        apply_battery_locked(battery_pct);
        lvgl_port_unlock();
    }
}

static void apply_status_visuals_locked(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    int battery_pct)
{
    const char *badge = "待机";
    const char *prompt = "按 OK 开始录音";
    uint32_t pill_bg = COLOR_TEAL;
    uint32_t pill_fg = COLOR_BG_DEEP;
    uint32_t border = COLOR_BORDER;
    bool is_rec = false;

    switch (state) {
    case ECHOBEAN_STATE_RECORDING:
        badge = "● 录音中";
        pill_bg = COLOR_RED;
        pill_fg = COLOR_TEXT_PRIMARY;
        border = COLOR_RED;
        is_rec = true;
        break;
    case ECHOBEAN_STATE_OFFLINE_RECORDING:
        badge = "● 离线录音";
        pill_bg = COLOR_AMBER;
        pill_fg = COLOR_BG_DEEP;
        border = COLOR_AMBER;
        is_rec = true;
        break;
    case ECHOBEAN_STATE_BLE_RECORDING:
        badge = "● 蓝牙录音";
        pill_bg = COLOR_BLUE;
        pill_fg = COLOR_TEXT_PRIMARY;
        border = COLOR_BLUE;
        is_rec = true;
        break;
    case ECHOBEAN_STATE_CONNECTING:
    case ECHOBEAN_STATE_SYNCING:
        badge = s_ui.ble_mode ? "蓝牙同步" : "同步中";
        prompt = s_ui.ble_mode ? "正在传回 iPhone..." : "正在传回 Mac...";
        pill_bg = COLOR_INDIGO;
        pill_fg = COLOR_TEXT_PRIMARY;
        border = COLOR_INDIGO;
        break;
    case ECHOBEAN_STATE_ERROR:
        badge = "未连接";
        prompt = "按 OK 离线录音";
        pill_bg = COLOR_AMBER;
        pill_fg = COLOR_BG_DEEP;
        border = COLOR_AMBER;
        break;
    case ECHOBEAN_STATE_IDLE:
    default:
        if (s_ui.ble_mode) {
            bool phone_ready = s_ui.ble_audio_subscribed || s_ui.ble_phone_connected;
            badge = phone_ready ? "手机已连" : "蓝牙待机";
            prompt = s_ui.ble_audio_subscribed ? "按 OK 蓝牙录音" : "按 OK 离线录音";
            pill_bg = phone_ready ? COLOR_BLUE : COLOR_INDIGO;
            pill_fg = COLOR_TEXT_PRIMARY;
            border = phone_ready ? COLOR_BLUE : COLOR_BORDER;
        } else {
            badge = s_ui.mac_connected ? "待机就绪" : "离线就绪";
            prompt = s_ui.mac_connected ? "按 OK 开始录音" : "按 OK 离线录音";
            pill_bg = s_ui.mac_connected ? COLOR_TEAL : COLOR_AMBER;
            pill_fg = COLOR_BG_DEEP;
            border = s_ui.mac_connected ? COLOR_TEAL_BG : COLOR_BORDER;
        }
        break;
    }

    lv_obj_remove_flag(s_ui.wave_box, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(s_ui.setup_menu_box, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(s_ui.setup_box, LV_OBJ_FLAG_HIDDEN);

    lv_label_set_text(s_ui.lbl_badge, badge);
    lv_obj_set_style_bg_color(s_ui.badge_pill, lv_color_hex(pill_bg), 0);
    lv_obj_set_style_text_color(s_ui.lbl_badge, lv_color_hex(pill_fg), 0);
    lv_obj_set_style_border_color(s_ui.hero_card, lv_color_hex(border), 0);

    char seg_cnt[32];
    if (s_ui.offline_pending > 0) {
        snprintf(seg_cnt, sizeof(seg_cnt), "待传 %u 段", (unsigned)s_ui.offline_pending);
        lv_obj_set_style_text_color(s_ui.lbl_seg_count, lv_color_hex(COLOR_AMBER), 0);
    } else {
        snprintf(seg_cnt, sizeof(seg_cnt), "已存 %lu 段", (unsigned long)committed_chunks);
        lv_obj_set_style_text_color(s_ui.lbl_seg_count, lv_color_hex(COLOR_TEXT_MUTED), 0);
    }
    lv_label_set_text(s_ui.lbl_seg_count, seg_cnt);

    if (is_rec) {
        lv_obj_remove_flag(s_ui.lbl_timer, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.lbl_hero_prompt, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_add_flag(s_ui.lbl_timer, LV_OBJ_FLAG_HIDDEN);
        lv_obj_remove_flag(s_ui.lbl_hero_prompt, LV_OBJ_FLAG_HIDDEN);
        lv_label_set_text(s_ui.lbl_hero_prompt, prompt);
        apply_waveform_bars_locked(false, 0, false);
    }

    apply_dock_mode_locked(false, false, is_rec);

    if (battery_pct >= 0) {
        apply_battery_locked(battery_pct);
    }
}

void passport_ui_set_status(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    int battery_pct,
    const char *status_text)
{
    (void)status_text;
    if (!s_ui.initialized) {
        return;
    }
    s_ui.in_setup_ap = false;
    s_ui.in_setup_easy = false;
    s_ui.last_state = state;
    s_ui.last_chunks = committed_chunks;
    if (battery_pct >= 0) {
        s_ui.last_bat = battery_pct;
    }
    if (state != ECHOBEAN_STATE_RECORDING &&
        state != ECHOBEAN_STATE_OFFLINE_RECORDING &&
        state != ECHOBEAN_STATE_BLE_RECORDING) {
        s_ui.highlight_until_ms = 0;
        s_ui.smooth_level = 0;
    }

    if (lvgl_port_lock(0)) {
        apply_status_visuals_locked(state, committed_chunks, battery_pct);
        lvgl_port_unlock();
    }
}

void passport_ui_set_network(
    const char *wifi_ssid,
    const char *mac_host,
    uint16_t port,
    bool mdns_scanning)
{
    if (!s_ui.initialized) {
        return;
    }
    s_ui.mac_connected = (mac_host && mac_host[0] != '\0');

    char net_buf[128];
    if (s_ui.mac_connected) {
        snprintf(net_buf, sizeof(net_buf), LV_SYMBOL_WIFI " Mac %.64s:%u", mac_host, (unsigned)port);
    } else if (mdns_scanning) {
        snprintf(net_buf, sizeof(net_buf), LV_SYMBOL_WIFI " 正在查找 Mac...");
    } else if (wifi_ssid && wifi_ssid[0] != '\0') {
        snprintf(net_buf, sizeof(net_buf), LV_SYMBOL_WIFI " %.48s", wifi_ssid);
    } else {
        snprintf(net_buf, sizeof(net_buf), LV_SYMBOL_WIFI " 离线模式 · 闪存可用");
    }

    if (lvgl_port_lock(0)) {
        lv_label_set_text(s_ui.lbl_net_line, net_buf);
        lv_obj_set_style_bg_color(
            s_ui.conn_dot,
            lv_color_hex(s_ui.mac_connected ? COLOR_TEAL : COLOR_AMBER),
            0);
        if (!s_ui.in_setup_ap && s_ui.last_state == ECHOBEAN_STATE_IDLE) {
            apply_status_visuals_locked(s_ui.last_state, s_ui.last_chunks, -1);
        }
        lvgl_port_unlock();
    }
}

void passport_ui_set_ble_mode(
    bool enabled,
    bool phone_connected,
    bool audio_subscribed)
{
    if (!s_ui.initialized) {
        return;
    }
    s_ui.ble_mode = enabled;
    s_ui.ble_phone_connected = phone_connected;
    s_ui.ble_audio_subscribed = audio_subscribed;

    const char *net_line = LV_SYMBOL_BLUETOOTH " 等待 iPhone 连接";
    uint32_t dot_col = COLOR_AMBER;
    if (audio_subscribed) {
        net_line = LV_SYMBOL_BLUETOOTH " 手机已连 · 实时传 iPhone";
        dot_col = COLOR_BLUE;
    } else if (phone_connected) {
        net_line = LV_SYMBOL_BLUETOOTH " 手机已连 · 准备就绪";
        dot_col = COLOR_TEAL;
    }

    if (enabled && s_ui.offline_pending == 0 && !s_ui.in_setup_ap && !s_ui.in_setup_easy) {
        snprintf(s_ui.saved_seg_line, sizeof(s_ui.saved_seg_line), "长按 UP 切 Wi-Fi · DN 配网");
    }

    if (lvgl_port_lock(0)) {
        if (enabled && !s_ui.in_setup_ap && !s_ui.in_setup_easy) {
            lv_label_set_text(s_ui.lbl_net_line, net_line);
            lv_obj_set_style_text_color(
                s_ui.lbl_net_line,
                lv_color_hex(audio_subscribed ? COLOR_MINT : COLOR_TEXT_SOFT),
                0);
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(dot_col), 0);

            int64_t now_ms = esp_timer_get_time() / 1000LL;
            if (s_ui.toast_until_ms <= now_ms) {
                lv_label_set_text(s_ui.lbl_seg_line, s_ui.saved_seg_line);
                lv_obj_set_style_text_color(
                    s_ui.lbl_seg_line,
                    lv_color_hex(s_ui.offline_pending > 0 ? COLOR_AMBER : COLOR_TEXT_MUTED),
                    0);
            }
            if (s_ui.last_state == ECHOBEAN_STATE_IDLE) {
                apply_status_visuals_locked(s_ui.last_state, s_ui.last_chunks, -1);
            }
        }
        lvgl_port_unlock();
    }
}

void passport_ui_set_recording_elapsed(uint32_t elapsed_sec)
{
    if (!s_ui.initialized || s_ui.in_setup_ap) {
        return;
    }
    uint32_t mins = elapsed_sec / 60U;
    uint32_t secs = elapsed_sec % 60U;
    char buf[16];
    snprintf(buf, sizeof(buf), "%02lu:%02lu", (unsigned long)mins, (unsigned long)secs);

    if (lvgl_port_lock(0)) {
        lv_label_set_text(s_ui.lbl_timer, buf);
        lvgl_port_unlock();
    }
}

void passport_ui_set_audio_level(uint8_t level_pct)
{
    if (!s_ui.initialized || s_ui.in_setup_ap ||
        (s_ui.last_state != ECHOBEAN_STATE_RECORDING &&
         s_ui.last_state != ECHOBEAN_STATE_OFFLINE_RECORDING &&
         s_ui.last_state != ECHOBEAN_STATE_BLE_RECORDING)) {
        return;
    }
    /* Fast attack, smooth decay for tactile meter feel */
    if (level_pct >= s_ui.smooth_level) {
        s_ui.smooth_level = level_pct;
    } else {
        s_ui.smooth_level = (uint8_t)((s_ui.smooth_level * 2U + level_pct) / 3U);
    }
    s_ui.wave_phase++;

    int64_t now_ms = esp_timer_get_time() / 1000LL;
    bool hl_active = (s_ui.highlight_until_ms > now_ms);

    if (lvgl_port_lock(0)) {
        apply_waveform_bars_locked(true, s_ui.smooth_level, hl_active);
        lvgl_port_unlock();
    }
}

void passport_ui_set_offline_pending(size_t pending_count)
{
    if (!s_ui.initialized) {
        return;
    }
    s_ui.offline_pending = pending_count;
    if (!s_ui.in_setup_ap && !s_ui.in_setup_easy) {
        if (pending_count > 0) {
            snprintf(
                s_ui.saved_seg_line,
                sizeof(s_ui.saved_seg_line),
                s_ui.ble_mode ? "离线待传 %u 段 · 连手机自动传" : "离线待传 %u 段 · 连网自动传",
                (unsigned)pending_count);
        } else {
            snprintf(
                s_ui.saved_seg_line,
                sizeof(s_ui.saved_seg_line),
                s_ui.ble_mode ? "长按 UP 切 Wi-Fi · DN 配网" : "长按 UP 蓝牙手机 · DN 配网");
        }
    }

    if (lvgl_port_lock(0)) {
        if (!s_ui.in_setup_ap && !s_ui.in_setup_easy) {
            char seg_cnt[32];
            if (pending_count > 0) {
                snprintf(seg_cnt, sizeof(seg_cnt), "待传 %u 段", (unsigned)pending_count);
                lv_obj_set_style_text_color(s_ui.lbl_seg_count, lv_color_hex(COLOR_AMBER), 0);
            } else {
                snprintf(seg_cnt, sizeof(seg_cnt), "已存 %lu 段", (unsigned long)s_ui.last_chunks);
                lv_obj_set_style_text_color(s_ui.lbl_seg_count, lv_color_hex(COLOR_TEXT_MUTED), 0);
            }
            lv_label_set_text(s_ui.lbl_seg_count, seg_cnt);

            int64_t now_ms = esp_timer_get_time() / 1000LL;
            if (s_ui.toast_until_ms <= now_ms) {
                lv_label_set_text(s_ui.lbl_seg_line, s_ui.saved_seg_line);
                lv_obj_set_style_text_color(
                    s_ui.lbl_seg_line,
                    lv_color_hex(pending_count > 0 ? COLOR_AMBER : COLOR_TEXT_MUTED),
                    0);
            }
        }
        lvgl_port_unlock();
    }
}

void passport_ui_flash_highlight(void)
{
    if (!s_ui.initialized || s_ui.in_setup_ap) {
        return;
    }
    int64_t now_ms = esp_timer_get_time() / 1000LL;
    s_ui.highlight_until_ms = now_ms + 1800LL;
    s_ui.toast_until_ms = now_ms + 2200LL;

    if (lvgl_port_lock(0)) {
        lv_label_set_text(s_ui.lbl_badge, "★ 重点已标");
        lv_obj_set_style_bg_color(s_ui.badge_pill, lv_color_hex(COLOR_AMBER), 0);
        lv_obj_set_style_text_color(s_ui.lbl_badge, lv_color_hex(COLOR_BG_DEEP), 0);
        lv_obj_set_style_border_color(s_ui.hero_card, lv_color_hex(COLOR_AMBER), 0);
        apply_waveform_bars_locked(true, s_ui.smooth_level > 30 ? s_ui.smooth_level : 55, true);

        lv_label_set_text(s_ui.lbl_seg_line, "★ 本段已标为重点");
        lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_AMBER), 0);
        lvgl_port_unlock();
    }
}

void passport_ui_show_toast(const char *msg, uint32_t accent_hex, uint32_t duration_ms)
{
    if (!s_ui.initialized || !msg) {
        return;
    }
    int64_t now_ms = esp_timer_get_time() / 1000LL;
    s_ui.toast_until_ms = now_ms + (int64_t)(duration_ms ? duration_ms : 1600U);

    if (lvgl_port_lock(0)) {
        lv_label_set_text(s_ui.lbl_seg_line, msg);
        lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(accent_hex ? accent_hex : COLOR_MINT), 0);
        lvgl_port_unlock();
    }
}

void passport_ui_tick(int64_t now_ms)
{
    if (!s_ui.initialized) {
        return;
    }
    bool restore_hl = (s_ui.highlight_until_ms > 0 && now_ms >= s_ui.highlight_until_ms);
    bool restore_toast = (s_ui.toast_until_ms > 0 && now_ms >= s_ui.toast_until_ms);
    if (!restore_hl && !restore_toast) {
        return;
    }

    if (restore_hl) {
        s_ui.highlight_until_ms = 0;
    }
    if (restore_toast) {
        s_ui.toast_until_ms = 0;
    }

    if (lvgl_port_lock(0)) {
        if (restore_hl && !s_ui.in_setup_ap) {
            apply_status_visuals_locked(s_ui.last_state, s_ui.last_chunks, -1);
        }
        if (restore_toast) {
            lv_label_set_text(s_ui.lbl_seg_line, s_ui.saved_seg_line);
            lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_TEXT_MUTED), 0);
        }
        lvgl_port_unlock();
    }
}

void passport_ui_set_last_segment(
    uint32_t seg_num,
    bool is_highlight,
    const char *transcript)
{
    if (!s_ui.initialized) {
        return;
    }

    size_t utf8_chars = 0;
    if (transcript) {
        for (size_t i = 0; transcript[i] != '\0'; ++i) {
            if (((unsigned char)transcript[i] & 0xC0U) != 0x80U) {
                utf8_chars++;
            }
        }
    }

    if (utf8_chars > 0) {
        snprintf(
            s_ui.saved_seg_line,
            sizeof(s_ui.saved_seg_line),
            "#%lu %s已入库 (%u字)",
            (unsigned long)seg_num,
            is_highlight ? "★ " : "",
            (unsigned)utf8_chars);
    } else {
        snprintf(
            s_ui.saved_seg_line,
            sizeof(s_ui.saved_seg_line),
            "#%lu %s已同步至 Mac",
            (unsigned long)seg_num,
            is_highlight ? "★ " : "");
    }

    if (lvgl_port_lock(0)) {
        char seg_cnt[32];
        snprintf(seg_cnt, sizeof(seg_cnt), "已存 %lu 段", (unsigned long)seg_num);
        lv_label_set_text(s_ui.lbl_seg_count, seg_cnt);

        lv_label_set_text(s_ui.lbl_seg_line, s_ui.saved_seg_line);
        lv_obj_set_style_text_color(
            s_ui.lbl_seg_line,
            lv_color_hex(is_highlight ? COLOR_AMBER : COLOR_MINT),
            0);
        lvgl_port_unlock();
    }
    s_ui.toast_until_ms = (esp_timer_get_time() / 1000LL) + 2500LL;
}

void passport_ui_show_setup_easy(const char *blufi_name)
{
    if (!s_ui.initialized) {
        return;
    }
    s_ui.in_setup_ap = true;
    s_ui.in_setup_easy = true;
    s_ui.highlight_until_ms = 0;
    s_ui.toast_until_ms = 0;
    snprintf(
        s_ui.blufi_name,
        sizeof(s_ui.blufi_name),
        "%s",
        (blufi_name && blufi_name[0] != '\0') ? blufi_name : ECHOBEAN_BLUFI_DEVICE_NAME);

    if (lvgl_port_lock(0)) {
        lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_BLUE), 0);

        lv_label_set_text(s_ui.lbl_badge, "选择配网");
        lv_obj_set_style_bg_color(s_ui.badge_pill, lv_color_hex(COLOR_INDIGO), 0);
        lv_obj_set_style_text_color(s_ui.lbl_badge, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
        lv_obj_set_style_border_color(s_ui.hero_card, lv_color_hex(COLOR_INDIGO), 0);
        lv_label_set_text(s_ui.lbl_seg_count, "USB+蓝牙");

        lv_obj_add_flag(s_ui.wave_box, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.lbl_timer, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.lbl_hero_prompt, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.setup_box, LV_OBJ_FLAG_HIDDEN);
        lv_obj_remove_flag(s_ui.setup_menu_box, LV_OBJ_FLAG_HIDDEN);

        apply_setup_selection_locked(PASSPORT_SETUP_OPT_USB);
        apply_dock_mode_locked(false, true, false);
        lvgl_port_unlock();
    }
}

void passport_ui_set_setup_selection(passport_setup_option_t opt)
{
    if (!s_ui.initialized || !s_ui.in_setup_easy) {
        return;
    }
    if (lvgl_port_lock(0)) {
        apply_setup_selection_locked(opt);
        lvgl_port_unlock();
    }
}

void passport_ui_set_setup_usb_status(bool saved, const char *line1, const char *line2)
{
    if (!s_ui.initialized) {
        return;
    }
    if (lvgl_port_lock(0)) {
        if (saved) {
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_TEAL), 0);
            lv_label_set_text(s_ui.lbl_badge, "配网成功");
            lv_obj_set_style_bg_color(s_ui.badge_pill, lv_color_hex(COLOR_TEAL), 0);
            lv_obj_set_style_text_color(s_ui.lbl_badge, lv_color_hex(COLOR_BG_DEEP), 0);
            lv_obj_set_style_border_color(s_ui.hero_card, lv_color_hex(COLOR_TEAL), 0);
        } else {
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_MINT), 0);
        }
        if (line1) {
            lv_label_set_text(s_ui.lbl_net_line, line1);
            lv_obj_set_style_text_color(
                s_ui.lbl_net_line,
                lv_color_hex(saved ? COLOR_MINT : COLOR_TEAL),
                0);
        }
        if (line2) {
            lv_label_set_text(s_ui.lbl_seg_line, line2);
            lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
        }
        lvgl_port_unlock();
    }
}

void passport_ui_set_blufi_state(echobean_blufi_state_t state, const char *detail)
{
    (void)detail;
    if (!s_ui.initialized || !s_ui.in_setup_easy) {
        return;
    }

    if (lvgl_port_lock(0)) {
        switch (state) {
        case ECHOBEAN_BLUFI_STATE_ADVERTISING:
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_BLUE), 0);
            if (s_ui.setup_opt == PASSPORT_SETUP_OPT_BLUFI) {
                lv_label_set_text(s_ui.lbl_seg_line, "蓝牙广播中 · 微信搜蓝牙配网");
                lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_TEXT_SOFT), 0);
            }
            break;
        case ECHOBEAN_BLUFI_STATE_BLE_CONNECTED:
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_MINT), 0);
            lv_label_set_text(s_ui.lbl_seg_line, "蓝牙已连，微信选 Wi-Fi");
            lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_MINT), 0);
            break;
        case ECHOBEAN_BLUFI_STATE_WIFI_CONNECTING:
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_AMBER), 0);
            lv_label_set_text(s_ui.lbl_seg_line, "正在连接 Wi-Fi...");
            lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_AMBER), 0);
            break;
        case ECHOBEAN_BLUFI_STATE_WIFI_CONNECTED:
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_TEAL), 0);
            lv_label_set_text(s_ui.lbl_badge, "配网成功");
            lv_obj_set_style_bg_color(s_ui.badge_pill, lv_color_hex(COLOR_TEAL), 0);
            lv_obj_set_style_text_color(s_ui.lbl_badge, lv_color_hex(COLOR_BG_DEEP), 0);
            lv_obj_set_style_border_color(s_ui.hero_card, lv_color_hex(COLOR_TEAL), 0);
            lv_label_set_text(s_ui.lbl_seg_line, "Wi-Fi 已保存，重启中...");
            lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_MINT), 0);
            break;
        case ECHOBEAN_BLUFI_STATE_WIFI_FAILED:
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_RED), 0);
            lv_label_set_text(s_ui.lbl_seg_line, "Wi-Fi 连接失败，请重试");
            lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_AMBER), 0);
            break;
        case ECHOBEAN_BLUFI_STATE_ERROR:
            lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_RED), 0);
            lv_label_set_text(s_ui.lbl_seg_line, "蓝牙异常，长按 DN 切热点");
            lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_AMBER), 0);
            break;
        default:
            break;
        }
        lvgl_port_unlock();
    }
}

void passport_ui_show_setup_ap(const char *ap_ssid, const char *portal_url)
{
    if (!s_ui.initialized) {
        return;
    }
    s_ui.in_setup_ap = true;
    s_ui.in_setup_easy = false;
    s_ui.highlight_until_ms = 0;
    s_ui.toast_until_ms = 0;

    if (lvgl_port_lock(0)) {
        lv_obj_set_style_bg_color(s_ui.conn_dot, lv_color_hex(COLOR_INDIGO), 0);

        lv_label_set_text(s_ui.lbl_badge, "热点配网");
        lv_obj_set_style_bg_color(s_ui.badge_pill, lv_color_hex(COLOR_INDIGO), 0);
        lv_obj_set_style_text_color(s_ui.lbl_badge, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
        lv_obj_set_style_border_color(s_ui.hero_card, lv_color_hex(COLOR_INDIGO), 0);
        lv_label_set_text(s_ui.lbl_seg_count, "备用模式");

        lv_obj_add_flag(s_ui.wave_box, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.lbl_timer, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.lbl_hero_prompt, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(s_ui.setup_menu_box, LV_OBJ_FLAG_HIDDEN);
        lv_obj_remove_flag(s_ui.setup_box, LV_OBJ_FLAG_HIDDEN);

        lv_label_set_text(s_ui.lbl_ap_step1, "1. 手机连热点");
        lv_obj_set_style_text_font(s_ui.lbl_ap_ssid, &lv_font_montserrat_14, 0);
        lv_obj_set_style_text_color(s_ui.lbl_ap_ssid, lv_color_hex(COLOR_MINT), 0);
        lv_label_set_text(s_ui.lbl_ap_ssid, ap_ssid ? ap_ssid : "Echooooo-Passport");

        lv_label_set_text(s_ui.lbl_ap_step2, "2. 浏览器打开");
        lv_obj_set_style_text_font(s_ui.lbl_ap_url, &lv_font_montserrat_14, 0);
        lv_obj_set_style_text_color(s_ui.lbl_ap_url, lv_color_hex(COLOR_TEXT_PRIMARY), 0);
        lv_label_set_text(s_ui.lbl_ap_url, portal_url ? portal_url : "http://192.168.4.1");

        lv_label_set_text(s_ui.lbl_net_line, LV_SYMBOL_WIFI " 仅支持 2.4GHz Wi-Fi");
        lv_obj_set_style_text_color(s_ui.lbl_net_line, lv_color_hex(COLOR_TEXT_SOFT), 0);
        lv_label_set_text(s_ui.lbl_seg_line, "配好后自动发现局域网 Mac");
        lv_obj_set_style_text_color(s_ui.lbl_seg_line, lv_color_hex(COLOR_TEXT_MUTED), 0);

        lv_label_set_text(s_ui.lbl_setup_exit, "按 OK 或 DN 返回");
        apply_dock_mode_locked(true, false, false);
        lvgl_port_unlock();
    }
}

#else

/* Host unit-test stubs */
int passport_ui_init(void) { return 0; }
void passport_ui_set_brightness(uint8_t percent) { (void)percent; }
void passport_ui_set_status(
    echobean_stream_state_t state,
    uint32_t committed_chunks,
    int battery_pct,
    const char *status_text)
{
    (void)state;
    (void)committed_chunks;
    (void)battery_pct;
    (void)status_text;
}
void passport_ui_set_battery(int battery_pct) { (void)battery_pct; }
void passport_ui_set_network(
    const char *wifi_ssid,
    const char *mac_host,
    uint16_t port,
    bool mdns_scanning)
{
    (void)wifi_ssid;
    (void)mac_host;
    (void)port;
    (void)mdns_scanning;
}
void passport_ui_set_ble_mode(
    bool enabled,
    bool phone_connected,
    bool audio_subscribed)
{
    (void)enabled;
    (void)phone_connected;
    (void)audio_subscribed;
}
void passport_ui_set_recording_elapsed(uint32_t elapsed_sec) { (void)elapsed_sec; }
void passport_ui_set_audio_level(uint8_t level_pct) { (void)level_pct; }
void passport_ui_set_offline_pending(size_t pending_count) { (void)pending_count; }
void passport_ui_flash_highlight(void) {}
void passport_ui_show_toast(const char *msg, uint32_t accent_hex, uint32_t duration_ms)
{
    (void)msg;
    (void)accent_hex;
    (void)duration_ms;
}
void passport_ui_tick(int64_t now_ms) { (void)now_ms; }
void passport_ui_set_last_segment(uint32_t seg_num, bool is_highlight, const char *transcript)
{
    (void)seg_num;
    (void)is_highlight;
    (void)transcript;
}
void passport_ui_show_setup_easy(const char *blufi_name)
{
    (void)blufi_name;
}
void passport_ui_set_setup_selection(passport_setup_option_t opt)
{
    (void)opt;
}
void passport_ui_set_setup_usb_status(bool saved, const char *line1, const char *line2)
{
    (void)saved;
    (void)line1;
    (void)line2;
}
void passport_ui_set_blufi_state(echobean_blufi_state_t state, const char *detail)
{
    (void)state;
    (void)detail;
}
void passport_ui_show_setup_ap(const char *ap_ssid, const char *portal_url)
{
    (void)ap_ssid;
    (void)portal_url;
}

#endif
