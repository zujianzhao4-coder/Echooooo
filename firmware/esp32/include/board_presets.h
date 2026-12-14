#pragma once

/**
 * EchoBean ESP32 Board Pinout & Peripheral Presets
 *
 * Select one target via PlatformIO build_flags (-D BOARD_*) or uncomment one
 * define below when compiling inside Arduino IDE.
 *
 * Supported targets:
 *   - BOARD_ESP32S3_INMP441    : ESP32-S3 DevKitC-1 + INMP441 I2S MEMS mic
 *   - BOARD_XIAO_ESP32S3_SENSE : Seeed XIAO ESP32S3 Sense (onboard PDM mic)
 *   - BOARD_ESP32_INMP441      : Generic ESP32 (WROOM-32) + INMP441 I2S mic
 */

#if !defined(BOARD_ESP32S3_INMP441) && !defined(BOARD_XIAO_ESP32S3_SENSE) && !defined(BOARD_ESP32_INMP441)
  #define BOARD_ESP32S3_INMP441
#endif

// ============================================================================
// 1. ESP32-S3 DevKitC-1 + INMP441 (Standard I2S 24-bit in 32-bit slot)
// ============================================================================
// Wiring (INMP441 -> ESP32-S3):
//   VDD -> 3V3
//   GND -> GND
//   L/R -> GND   (Left channel; pull to 3V3 only if switching to Right channel)
//   SCK -> GPIO 4  (I2S BCLK)
//   WS  -> GPIO 5  (I2S LRCLK / Word Select)
//   SD  -> GPIO 6  (I2S Data In)
//   BTN -> GPIO 0  (Onboard BOOT button, active LOW, triggers highlight tag)
//   LED -> GPIO 2  (External status LED + 220ohm resistor, active HIGH;
//                   note DevKitC-1 onboard WS2812 RGB on GPIO48 is not driven here)
#if defined(BOARD_ESP32S3_INMP441)
  #define ECHOBEAN_BOARD_NAME    "esp32s3_inmp441"
  #define I2S_USE_PDM            0
  #define I2S_SCK_PIN            4
  #define I2S_WS_PIN             5
  #define I2S_SD_PIN             6
  #define I2S_SAMPLE_BITS_32     1
  #define BUTTON_PIN             0
  #define BUTTON_ACTIVE_LOW      1
  #define LED_PIN                2
  #define LED_ACTIVE_HIGH        1
  #define BATTERY_ADC_PIN        -1

// ============================================================================
// 2. Seeed Studio XIAO ESP32S3 Sense (Built-in MSM261D3526H1CPM PDM Mic)
// ============================================================================
// Hardware mapping (no external mic wiring needed when Sense shield attached):
//   PDM CLK  -> GPIO 42 (fixed B2B header pin on Sense expansion board)
//   PDM DATA -> GPIO 41 (fixed B2B header pin on Sense expansion board)
//   BTN      -> GPIO 0  (Onboard BOOT button, active LOW, triggers highlight)
//   LED      -> GPIO 21 (Onboard orange User LED, active LOW)
#elif defined(BOARD_XIAO_ESP32S3_SENSE)
  #define ECHOBEAN_BOARD_NAME    "xiao_esp32s3_sense"
  #define I2S_USE_PDM            1
  #define I2S_SCK_PIN            -1
  #define I2S_WS_PIN             42
  #define I2S_SD_PIN             41
  #define I2S_SAMPLE_BITS_32     0
  #define BUTTON_PIN             0
  #define BUTTON_ACTIVE_LOW      1
  #define LED_PIN                21
  #define LED_ACTIVE_HIGH        0
  #define BATTERY_ADC_PIN        -1

// ============================================================================
// 3. Generic ESP32 DevKit (WROOM-32) + INMP441 (Standard I2S)
// ============================================================================
// Wiring (INMP441 -> ESP32):
//   VDD -> 3V3
//   GND -> GND
//   L/R -> GND   (Left channel)
//   SCK -> GPIO 26 (I2S BCLK)
//   WS  -> GPIO 25 (I2S LRCLK / Word Select)
//   SD  -> GPIO 33 (I2S Data In)
//   BTN -> GPIO 0  (Onboard BOOT button, active LOW, triggers highlight tag)
//   LED -> GPIO 2  (Onboard blue LED on most DevKit v1 boards, active HIGH)
#elif defined(BOARD_ESP32_INMP441)
  #define ECHOBEAN_BOARD_NAME    "esp32_inmp441"
  #define I2S_USE_PDM            0
  #define I2S_SCK_PIN            26
  #define I2S_WS_PIN             25
  #define I2S_SD_PIN             33
  #define I2S_SAMPLE_BITS_32     1
  #define BUTTON_PIN             0
  #define BUTTON_ACTIVE_LOW      1
  #define LED_PIN                2
  #define LED_ACTIVE_HIGH        1
  #define BATTERY_ADC_PIN        -1
#endif
