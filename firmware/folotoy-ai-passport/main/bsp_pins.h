#pragma once

/**
 * FoloToy AI Passport (ESP32-C3) Hardware Pinout & Bus Constants
 *
 * Target Hardware (verified against FoloToy/ai-passport):
 *   - MCU        : ESP32-C3 (RISC-V, 8MB Flash, 0 PSRAM)
 *   - Audio Codec: ES8311 on I2C0 (0x18) + I2S0
 *   - Fuel Gauge : CW2017 on I2C0 (0x63)
 *   - Display    : ST7789P3 2.4" (240x320) on SPI2 (MOSI=9, SCLK=8, CS=1, DC=20, RST=-1, BL=21)
 *   - Buttons    : 3-key resistive ladder on GPIO0 (ADC1_CH0: OK, UP, DOWN)
 *
 * When integrating inside FoloToy/ai-passport or xiaozhi-esp32, share the
 * existing I2C0 master bus handle rather than calling i2c_new_master_bus again.
 */

/* Target & memory profile */
#define FOLOTOY_TARGET_MCU            "esp32c3"
#define FOLOTOY_FLASH_SIZE_MB         8
#define FOLOTOY_PSRAM_KB              0

/* I2C0 bus shared by ES8311 codec and CW2017 fuel gauge */
#define FOLOTOY_I2C_PORT              0
#define FOLOTOY_I2C_SCL_GPIO          7
#define FOLOTOY_I2C_SDA_GPIO          10
#define FOLOTOY_I2C_FREQ_HZ           400000
#define FOLOTOY_ES8311_I2C_ADDR       0x18  /* 7-bit addr; esp_codec_dev takes 8-bit (0x30) */
#define FOLOTOY_CW2017_I2C_ADDR       0x63

/* CW2017 Fuel Gauge I2C registers */
#define FOLOTOY_CW2017_REG_VCELL_H    0x02
#define FOLOTOY_CW2017_REG_VCELL_L    0x03
#define FOLOTOY_CW2017_REG_SOC_INT    0x04
#define FOLOTOY_CW2017_REG_SOC_DEC    0x05
#define FOLOTOY_CW2017_REG_MODE       0x08

/* I2S0 full-duplex audio bus connected to ES8311 */
#define FOLOTOY_I2S_PORT              0
#define FOLOTOY_I2S_DOUT_GPIO         2
#define FOLOTOY_I2S_WS_GPIO           3
#define FOLOTOY_I2S_DIN_GPIO          4
#define FOLOTOY_I2S_BCLK_GPIO         5
#define FOLOTOY_I2S_MCLK_GPIO         6

/* Streaming audio frame geometry (120ms micro-frames, 0 PSRAM safe) */
#define FOLOTOY_AUDIO_SAMPLE_RATE     16000
#define FOLOTOY_AUDIO_CHANNELS        1
#define FOLOTOY_AUDIO_FRAME_MS        120
#define FOLOTOY_AUDIO_FRAME_SAMPLES   1920  /* 16000 * 0.12s */
#define FOLOTOY_PCM16_FRAME_BYTES     3840  /* 1920 * 2 bytes */
#define FOLOTOY_ADPCM_FRAME_BYTES     960   /* 1920 / 2 bytes (4:1 IMA-ADPCM) */

/* ST7789P3 2.4" Display (SPI2_HOST, official FoloToy/ai-passport pins) */
#define FOLOTOY_LCD_SPI_HOST          1     /* SPI2_HOST */
#define FOLOTOY_LCD_MOSI_GPIO         9
#define FOLOTOY_LCD_SCLK_GPIO         8
#define FOLOTOY_LCD_CS_GPIO           1
#define FOLOTOY_LCD_DC_GPIO           20
#define FOLOTOY_LCD_RST_GPIO          (-1)
#define FOLOTOY_LCD_BL_GPIO           21
#define FOLOTOY_LCD_PCLK_HZ           (80 * 1000 * 1000)
#define FOLOTOY_LCD_SPI_MODE          0
#define FOLOTOY_LCD_INVERT_COLOR      1
#define FOLOTOY_LCD_WIDTH             240
#define FOLOTOY_LCD_HEIGHT            320

/* 3-key ADC resistor ladder on GPIO0 (ADC1_CH0) */
#define FOLOTOY_ADC_BTN_GPIO          0
#define FOLOTOY_ADC_BTN_UNIT          0     /* ADC_UNIT_1 */
#define FOLOTOY_ADC_BTN_CHANNEL       0     /* ADC_CHANNEL_0 */

/* Continuous mV bands matching official FoloToy/ai-passport BSP_BTN_MV_TABLE */
#ifndef FOLOTOY_ADC_MV_UP_MAX
#define FOLOTOY_ADC_MV_UP_MAX         150   /* UP: 0..150 mV */
#endif
#ifndef FOLOTOY_ADC_MV_DOWN_MIN
#define FOLOTOY_ADC_MV_DOWN_MIN       151   /* DOWN: 151..447 mV */
#endif
#ifndef FOLOTOY_ADC_MV_DOWN_MAX
#define FOLOTOY_ADC_MV_DOWN_MAX       447
#endif
#ifndef FOLOTOY_ADC_MV_OK_MIN
#define FOLOTOY_ADC_MV_OK_MIN         448   /* OK: 448..1899 mV (up to 1900 mV ceiling) */
#endif
#ifndef FOLOTOY_ADC_MV_OK_MAX
#define FOLOTOY_ADC_MV_OK_MAX         1900
#endif
#ifndef FOLOTOY_ADC_MV_RELEASE_MIN
#define FOLOTOY_ADC_MV_RELEASE_MIN    1900  /* RELEASED: >= 1900 mV */
#endif

typedef enum {
    FOLOTOY_KEY_NONE = 0,
    FOLOTOY_KEY_OK   = 1,
    FOLOTOY_KEY_UP   = 2,
    FOLOTOY_KEY_DOWN = 3,
} folotoy_key_t;
