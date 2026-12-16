#pragma once

/**
 * Echooooo ESP32 Board Pinout & Peripheral Presets
 *
 * Select one target via PlatformIO build_flags (-D BOARD_*) or uncomment one
 * define below when compiling inside Arduino IDE.
 *
 * Supported targets:
 *   - BOARD_ESP32S3_INMP441          : ESP32-S3 DevKitC-1 + INMP441 I2S MEMS mic (¥28)
 *   - BOARD_ESP32C3_SUPERMINI_INMP441: ESP32-C3 SuperMini + INMP441 I2S MEMS mic (¥18 DIY 随身豆)
 *   - BOARD_M5STACK_ATOM_ECHO        : M5Stack Atom Echo all-in-one PDM mic + speaker cube
 *   - BOARD_XIAO_ESP32S3_SENSE       : Seeed XIAO ESP32S3 Sense (onboard PDM mic)
 *   - BOARD_ESP32_INMP441            : Generic ESP32 (WROOM-32) + INMP441 I2S mic
 */

#if !defined(BOARD_ESP32S3_INMP441) && \
    !defined(BOARD_ESP32C3_SUPERMINI_INMP441) && \
    !defined(BOARD_M5STACK_ATOM_ECHO) && \
    !defined(BOARD_XIAO_ESP32S3_SENSE) && \
    !defined(BOARD_ESP32_INMP441)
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
//   BTN -> GPIO 0  (Onboard BOOT button, active LOW)
//   LED -> GPIO 2  (External status LED + 220ohm resistor, active HIGH;
//                   note DevKitC-1 onboard WS2812 RGB on GPIO48 is not driven here)
#if defined(BOARD_ESP32S3_INMP441)
  #define ECHOBEAN_BOARD_NAME        "esp32s3_inmp441"
  #define I2S_USE_PDM                0
  #define I2S_SCK_PIN                4
  #define I2S_WS_PIN                 5
  #define I2S_SD_PIN                 6
  #define I2S_SAMPLE_BITS_32         1
  #define I2S_CHANNEL_FMT            I2S_CHANNEL_FMT_ONLY_LEFT
  #define BUTTON_PIN                 0
  #define BUTTON_ACTIVE_LOW          1
  #define BUTTON_HAS_INTERNAL_PULLUP 1
  #define LED_PIN                    2
  #define LED_ACTIVE_HIGH            1
  #define BATTERY_ADC_PIN            -1

// ============================================================================
// 2. ESP32-C3 SuperMini + INMP441 (¥18 Ultra-Compact DIY 随身录音豆, 0 PSRAM)
// ============================================================================
// Wiring (INMP441 -> ESP32-C3 SuperMini):
//   VDD -> 3V3
//   GND -> GND
//   L/R -> GND     (Left channel)
//   SCK -> GPIO 4  (I2S BCLK, safe non-strapping GPIO)
//   WS  -> GPIO 5  (I2S LRCLK / Word Select)
//   SD  -> GPIO 6  (I2S Data In)
//   BTN -> GPIO 9  (Onboard BOOT button, active LOW)
//   LED -> GPIO 8  (Onboard blue status LED, active LOW)
// Note: GPIO 18/19 are reserved for native USB-Serial/JTAG (1-click Mac pairing).
#elif defined(BOARD_ESP32C3_SUPERMINI_INMP441)
  #define ECHOBEAN_BOARD_NAME        "esp32c3_supermini_inmp441"
  #define I2S_USE_PDM                0
  #define I2S_SCK_PIN                4
  #define I2S_WS_PIN                 5
  #define I2S_SD_PIN                 6
  #define I2S_SAMPLE_BITS_32         1
  #define I2S_CHANNEL_FMT            I2S_CHANNEL_FMT_ONLY_LEFT
  #define BUTTON_PIN                 9
  #define BUTTON_ACTIVE_LOW          1
  #define BUTTON_HAS_INTERNAL_PULLUP 1
  #define LED_PIN                    8
  #define LED_ACTIVE_HIGH            0
  #define BATTERY_ADC_PIN            -1

// ============================================================================
// 3. M5Stack Atom Echo (ESP32-PICO-D4, Built-in SPM1423 PDM Mic + Speaker Cube)
// ============================================================================
// Hardware mapping (zero soldering! 24x24x17mm all-in-one cube):
//   PDM CLK  -> GPIO 33 (SPM1423 PDM Clock / I2S WS)
//   PDM DATA -> GPIO 23 (SPM1423 PDM Data In)
//   BTN      -> GPIO 39 (Front face tactile button, active LOW, external pull-up)
//   RGB LED  -> GPIO 27 (SK6812 NeoPixel; left -1 here to avoid raw GPIO toggle)
//   Speaker  -> NS4168 on BCLK=19, LRCK=33, DOUT=22 (RX mic mode only in this fw)
#elif defined(BOARD_M5STACK_ATOM_ECHO)
  #define ECHOBEAN_BOARD_NAME        "m5stack_atom_echo"
  #define I2S_USE_PDM                1
  #define I2S_SCK_PIN                -1
  #define I2S_WS_PIN                 33
  #define I2S_SD_PIN                 23
  #define I2S_SAMPLE_BITS_32         0
  #define I2S_CHANNEL_FMT            I2S_CHANNEL_FMT_ONLY_RIGHT
  #define BUTTON_PIN                 39
  #define BUTTON_ACTIVE_LOW          1
  #define BUTTON_HAS_INTERNAL_PULLUP 0
  #define LED_PIN                    -1
  #define LED_ACTIVE_HIGH            1
  #define BATTERY_ADC_PIN            -1

// ============================================================================
// 4. Seeed Studio XIAO ESP32S3 Sense (Built-in MSM261D3526H1CPM PDM Mic)
// ============================================================================
// Hardware mapping (no external mic wiring needed when Sense shield attached):
//   PDM CLK  -> GPIO 42 (fixed B2B header pin on Sense expansion board)
//   PDM DATA -> GPIO 41 (fixed B2B header pin on Sense expansion board)
//   BTN      -> GPIO 0  (Onboard BOOT button, active LOW)
//   LED      -> GPIO 21 (Onboard orange User LED, active LOW)
#elif defined(BOARD_XIAO_ESP32S3_SENSE)
  #define ECHOBEAN_BOARD_NAME        "xiao_esp32s3_sense"
  #define I2S_USE_PDM                1
  #define I2S_SCK_PIN                -1
  #define I2S_WS_PIN                 42
  #define I2S_SD_PIN                 41
  #define I2S_SAMPLE_BITS_32         0
  #define I2S_CHANNEL_FMT            I2S_CHANNEL_FMT_ONLY_LEFT
  #define BUTTON_PIN                 0
  #define BUTTON_ACTIVE_LOW          1
  #define BUTTON_HAS_INTERNAL_PULLUP 1
  #define LED_PIN                    21
  #define LED_ACTIVE_HIGH            0
  #define BATTERY_ADC_PIN            -1

// ============================================================================
// 5. Generic ESP32 DevKit (WROOM-32) + INMP441 (Standard I2S)
// ============================================================================
// Wiring (INMP441 -> ESP32):
//   VDD -> 3V3
//   GND -> GND
//   L/R -> GND   (Left channel)
//   SCK -> GPIO 26 (I2S BCLK)
//   WS  -> GPIO 25 (I2S LRCLK / Word Select)
//   SD  -> GPIO 33 (I2S Data In)
//   BTN -> GPIO 0  (Onboard BOOT button, active LOW)
//   LED -> GPIO 2  (Onboard blue LED on most DevKit v1 boards, active HIGH)
#elif defined(BOARD_ESP32_INMP441)
  #define ECHOBEAN_BOARD_NAME        "esp32_inmp441"
  #define I2S_USE_PDM                0
  #define I2S_SCK_PIN                26
  #define I2S_WS_PIN                 25
  #define I2S_SD_PIN                 33
  #define I2S_SAMPLE_BITS_32         1
  #define I2S_CHANNEL_FMT            I2S_CHANNEL_FMT_ONLY_LEFT
  #define BUTTON_PIN                 0
  #define BUTTON_ACTIVE_LOW          1
  #define BUTTON_HAS_INTERNAL_PULLUP 1
  #define LED_PIN                    2
  #define LED_ACTIVE_HIGH            1
  #define BATTERY_ADC_PIN            -1
#endif
