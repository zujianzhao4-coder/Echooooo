#include <Arduino.h>
#include <HTTPClient.h>
#include <WiFi.h>
#include <driver/i2s.h>
#include <esp_system.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "board_presets.h"

#if __has_include("config.h")
  #include "config.h"
#else
  #warning "include/config.h not found — using include/config.example.h placeholders"
  #include "config.example.h"
#endif

#ifndef ECHOBEAN_FIRMWARE_VERSION
  #define ECHOBEAN_FIRMWARE_VERSION "1.0.0"
#endif
#ifndef VAD_RMS_THRESHOLD
  #define VAD_RMS_THRESHOLD 220
#endif
#ifndef CHUNK_SEC
  #define CHUNK_SEC 15
#endif
#ifndef HEARTBEAT_INTERVAL_SEC
  #define HEARTBEAT_INTERVAL_SEC 30
#endif

#if I2S_USE_PDM && !defined(CONFIG_IDF_TARGET_ESP32S3) && !defined(CONFIG_IDF_TARGET_ESP32)
  #error "PDM RX capture is only supported on ESP32-S3 or ESP32 I2S0"
#endif

namespace {

constexpr i2s_port_t kI2sPort = I2S_NUM_0;
constexpr uint32_t kSampleRate = 16000;
constexpr uint16_t kChannels = 1;
constexpr size_t kFrameSamples = 512;  // 32 ms per read at 16 kHz
constexpr size_t kMinVoicedFrames = 5;  // ~160 ms speech prevents dropping short phrases
constexpr uint32_t kButtonDebounceMs = 60;
constexpr uint32_t kWifiConnectTimeoutMs = 15000;
constexpr uint32_t kWifiRetryIntervalMs = 10000;
constexpr uint32_t kUploadTimeoutMs = 20000;
constexpr uint8_t kMaxUploadRetries = 3;

int16_t* g_chunkBuf = nullptr;
size_t g_chunkCapacitySamples = 0;
float g_activeChunkSec = 0.0f;

String g_sessionId;
uint32_t g_seq = 0;
bool g_registered = false;
uint32_t g_lastHeartbeatMs = 0;
uint32_t g_lastWifiAttemptMs = 0;
float g_accumulatedSilenceSec = 0.0f;

volatile bool g_buttonIsrTriggered = false;
bool g_wasButtonPressed = false;
uint32_t g_lastButtonEdgeMs = 0;
bool g_chunkHighlighted = false;

void IRAM_ATTR onButtonInterrupt() {
  g_buttonIsrTriggered = true;
}

void setLed(bool on) {
#if LED_PIN >= 0
  digitalWrite(LED_PIN, (on == (LED_ACTIVE_HIGH != 0)) ? HIGH : LOW);
#else
  (void)on;
#endif
}

void blinkLed(uint8_t count, uint32_t onMs = 60, uint32_t offMs = 60) {
#if LED_PIN >= 0
  for (uint8_t i = 0; i < count; ++i) {
    setLed(true);
    delay(onMs);
    setLed(false);
    if (i + 1 < count) {
      delay(offMs);
    }
  }
#else
  (void)count;
  (void)onMs;
  (void)offMs;
#endif
}

String jsonEscape(const char* raw) {
  String out;
  if (!raw) return out;
  while (*raw) {
    char c = *raw++;
    if (c == '"' || c == '\\') {
      out += '\\';
      out += c;
    } else if (c == '\n') {
      out += "\\n";
    } else if (c == '\r') {
      out += "\\r";
    } else if (c == '\t') {
      out += "\\t";
    } else if (static_cast<uint8_t>(c) >= 0x20) {
      out += c;
    }
  }
  return out;
}

String urlEncode(const char* raw) {
  String out;
  if (!raw) return out;
  const char hex[] = "0123456789ABCDEF";
  while (*raw) {
    uint8_t c = static_cast<uint8_t>(*raw++);
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~') {
      out += static_cast<char>(c);
    } else {
      out += '%';
      out += hex[(c >> 4) & 0x0F];
      out += hex[c & 0x0F];
    }
  }
  return out;
}

String makeServerUrl(const String& path) {
  return String("http://") + ECHOBEAN_HOST + ":" + String(ECHOBEAN_PORT) + path;
}

void attachTokenHeader(HTTPClient& http) {
  if (strlen(ECHOBEAN_DEVICE_TOKEN) > 0) {
    http.addHeader("X-Device-Token", ECHOBEAN_DEVICE_TOKEN);
  }
}

float getFreeMemoryMb() {
  uint32_t totalBytes = ESP.getFreeHeap() + ESP.getFreePsram();
  return static_cast<float>(totalBytes) / (1024.0f * 1024.0f);
}

String makeSessionId() {
  uint64_t mac = ESP.getEfuseMac();
  uint32_t rnd = esp_random();
  char buf[32];
  snprintf(
      buf,
      sizeof(buf),
      "s_%04X%08X_%08X",
      static_cast<unsigned>((mac >> 32) & 0xFFFF),
      static_cast<unsigned>(mac & 0xFFFFFFFF),
      static_cast<unsigned>(rnd));
  return String(buf);
}

bool ensureWiFiConnected() {
  if (WiFi.status() == WL_CONNECTED) {
    return true;
  }
  uint32_t now = millis();
  if (g_lastWifiAttemptMs != 0 && (now - g_lastWifiAttemptMs) < kWifiRetryIntervalMs) {
    return false;
  }
  g_lastWifiAttemptMs = now;
  Serial.printf("[WiFi] Connecting to %s...\n", WIFI_SSID);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  WiFi.begin(WIFI_SSID, WIFI_PASS);

  uint32_t start = millis();
  while (WiFi.status() != WL_CONNECTED && (millis() - start) < kWifiConnectTimeoutMs) {
    setLed(((millis() / 150) % 2) == 0);
    delay(50);
  }
  setLed(false);

  if (WiFi.status() == WL_CONNECTED) {
    Serial.printf("[WiFi] Connected, IP=%s, RSSI=%d dBm\n",
                  WiFi.localIP().toString().c_str(),
                  WiFi.RSSI());
    return true;
  }
  Serial.println("[WiFi] Connection attempt timed out.");
  return false;
}

bool registerDevice() {
  if (WiFi.status() != WL_CONNECTED) return false;

  HTTPClient http;
  http.setTimeout(5000);
  if (!http.begin(makeServerUrl("/api/devices/register"))) {
    return false;
  }
  http.addHeader("Content-Type", "application/json");
  attachTokenHeader(http);

  String ipStr = WiFi.localIP().toString();
  String payload = String("{") +
      "\"device_id\":\"" + jsonEscape(ECHOBEAN_DEVICE_ID) + "\"," +
      "\"vendor\":\"esp32\"," +
      "\"device_name\":\"" + jsonEscape(ECHOBEAN_DEVICE_NAME) + "\"," +
      "\"firmware_version\":\"" + jsonEscape(ECHOBEAN_FIRMWARE_VERSION) + "\"," +
      "\"battery_pct\":null," +
      "\"storage_free_mb\":" + String(getFreeMemoryMb(), 2) + "," +
      "\"transport\":\"wifi\"," +
      "\"ip_address\":\"" + jsonEscape(ipStr.c_str()) + "\"," +
      "\"metadata\":{" +
        "\"board\":\"" + jsonEscape(ECHOBEAN_BOARD_NAME) + "\"," +
        "\"pdm\":" + String(I2S_USE_PDM ? "true" : "false") + "," +
        "\"chunk_sec\":" + String(g_activeChunkSec, 1) +
      "}" +
      "}";

  int code = http.POST(payload);
  String resp = http.getString();
  http.end();

  if (code >= 200 && code < 300) {
    g_registered = true;
    g_lastHeartbeatMs = millis();
    Serial.printf("[Device] Registered (%d): %s\n", code, resp.c_str());
    return true;
  }
  Serial.printf("[Device] Register failed (%d): %s\n", code, resp.c_str());
  return false;
}

void maybeSendHeartbeat() {
  if (WiFi.status() != WL_CONNECTED) return;

  uint32_t now = millis();
  uint32_t intervalMs = static_cast<uint32_t>(HEARTBEAT_INTERVAL_SEC) * 1000UL;
  if (intervalMs < 5000UL) intervalMs = 5000UL;
  if (g_registered && (now - g_lastHeartbeatMs) < intervalMs) {
    return;
  }

  if (!g_registered) {
    registerDevice();
    return;
  }

  g_lastHeartbeatMs = now;
  HTTPClient http;
  http.setTimeout(4000);
  String path = String("/api/devices/") + urlEncode(ECHOBEAN_DEVICE_ID) + "/heartbeat";
  if (!http.begin(makeServerUrl(path))) {
    return;
  }
  http.addHeader("Content-Type", "application/json");
  attachTokenHeader(http);

  String ipStr = WiFi.localIP().toString();
  String payload = String("{") +
      "\"battery_pct\":null," +
      "\"storage_free_mb\":" + String(getFreeMemoryMb(), 2) + "," +
      "\"firmware_version\":\"" + jsonEscape(ECHOBEAN_FIRMWARE_VERSION) + "\"," +
      "\"device_name\":\"" + jsonEscape(ECHOBEAN_DEVICE_NAME) + "\"," +
      "\"vendor\":\"esp32\"," +
      "\"transport\":\"wifi\"," +
      "\"ip_address\":\"" + jsonEscape(ipStr.c_str()) + "\"" +
      "}";

  int code = http.POST(payload);
  http.end();

  if (code == 404) {
    Serial.println("[Device] Server lost device state (404); re-registering...");
    g_registered = false;
    registerDevice();
  } else if (code < 200 || code >= 300) {
    Serial.printf("[Device] Heartbeat warning (%d)\n", code);
  }
}

bool initAudioCapture() {
  i2s_config_t cfg = {};
#if I2S_USE_PDM
  cfg.mode = static_cast<i2s_mode_t>(I2S_MODE_MASTER | I2S_MODE_RX | I2S_MODE_PDM);
  cfg.bits_per_sample = I2S_BITS_PER_SAMPLE_16BIT;
#else
  cfg.mode = static_cast<i2s_mode_t>(I2S_MODE_MASTER | I2S_MODE_RX);
  cfg.bits_per_sample = I2S_SAMPLE_BITS_32 ? I2S_BITS_PER_SAMPLE_32BIT : I2S_BITS_PER_SAMPLE_16BIT;
#endif
  cfg.sample_rate = kSampleRate;
  cfg.channel_format = I2S_CHANNEL_FMT_ONLY_LEFT;
  cfg.communication_format = I2S_COMM_FORMAT_STAND_I2S;
  cfg.intr_alloc_flags = ESP_INTR_FLAG_LEVEL1;
  cfg.dma_buf_count = 8;
  cfg.dma_buf_len = kFrameSamples;
  cfg.use_apll = false;
  cfg.tx_desc_auto_clear = false;
  cfg.fixed_mclk = 0;

  if (i2s_driver_install(kI2sPort, &cfg, 0, nullptr) != ESP_OK) {
    Serial.println("[I2S] i2s_driver_install failed");
    return false;
  }

  i2s_pin_config_t pins = {};
  pins.mck_io_num = I2S_PIN_NO_CHANGE;
#if I2S_USE_PDM
  pins.bck_io_num = I2S_PIN_NO_CHANGE;
#else
  pins.bck_io_num = I2S_SCK_PIN;
#endif
  pins.ws_io_num = I2S_WS_PIN;
  pins.data_out_num = I2S_PIN_NO_CHANGE;
  pins.data_in_num = I2S_SD_PIN;

  if (i2s_set_pin(kI2sPort, &pins) != ESP_OK) {
    Serial.println("[I2S] i2s_set_pin failed");
    return false;
  }
  i2s_zero_dma_buffer(kI2sPort);
  Serial.printf("[I2S] Initialized %s (%s mode, 16kHz mono)\n",
                ECHOBEAN_BOARD_NAME,
                I2S_USE_PDM ? "PDM" : "I2S");
  return true;
}

bool allocateChunkBuffer() {
  uint32_t requestedSec = CHUNK_SEC;
  if (requestedSec < 1) requestedSec = 10;
  if (requestedSec > 30) requestedSec = 30;

  size_t requestedSamples = static_cast<size_t>(requestedSec) * kSampleRate * kChannels;
  size_t requestedBytes = requestedSamples * sizeof(int16_t);

  if (psramFound()) {
    g_chunkBuf = static_cast<int16_t*>(ps_malloc(requestedBytes));
    if (g_chunkBuf != nullptr) {
      g_chunkCapacitySamples = requestedSamples;
      g_activeChunkSec = static_cast<float>(requestedSec);
      Serial.printf("[Mem] Allocated %u bytes in PSRAM (%u sec chunk)\n",
                    static_cast<unsigned>(requestedBytes),
                    static_cast<unsigned>(requestedSec));
      return true;
    }
  }

  // Fallback for non-PSRAM ESP32 boards: reserve 72 KB for WiFi/HTTP stack
  size_t maxBlock = ESP.getMaxAllocHeap();
  const size_t reserveBytes = 72 * 1024;
  size_t usableBytes = (maxBlock > reserveBytes) ? (maxBlock - reserveBytes) : 0;
  size_t maxSamples = usableBytes / sizeof(int16_t);
  size_t minSamples = 2 * kSampleRate;

  size_t allocSamples = (maxSamples < requestedSamples) ? maxSamples : requestedSamples;
  allocSamples = (allocSamples / kFrameSamples) * kFrameSamples;
  if (allocSamples < minSamples) {
    Serial.printf("[Mem] Insufficient DRAM (%u bytes max block)\n", static_cast<unsigned>(maxBlock));
    return false;
  }

  g_chunkBuf = static_cast<int16_t*>(malloc(allocSamples * sizeof(int16_t)));
  if (!g_chunkBuf) {
    return false;
  }
  g_chunkCapacitySamples = allocSamples;
  g_activeChunkSec = static_cast<float>(allocSamples) / static_cast<float>(kSampleRate);
  if (allocSamples < requestedSamples) {
    Serial.printf("[Mem] Non-PSRAM board: capped chunk buffer to %.1fs (%u bytes)\n",
                  g_activeChunkSec,
                  static_cast<unsigned>(allocSamples * sizeof(int16_t)));
  }
  return true;
}

size_t readAudioFrame(int16_t* dst, size_t maxSamples) {
#if I2S_USE_PDM || !I2S_SAMPLE_BITS_32
  size_t bytesRead = 0;
  esp_err_t err = i2s_read(
      kI2sPort,
      dst,
      maxSamples * sizeof(int16_t),
      &bytesRead,
      pdMS_TO_TICKS(100));
  if (err != ESP_OK) return 0;
  return bytesRead / sizeof(int16_t);
#else
  static int32_t raw32[kFrameSamples];
  size_t toRead = (maxSamples < kFrameSamples) ? maxSamples : kFrameSamples;
  size_t bytesRead = 0;
  esp_err_t err = i2s_read(
      kI2sPort,
      raw32,
      toRead * sizeof(int32_t),
      &bytesRead,
      pdMS_TO_TICKS(100));
  if (err != ESP_OK) return 0;
  size_t count = bytesRead / sizeof(int32_t);
  for (size_t i = 0; i < count; ++i) {
    // INMP441 delivers 24-bit left-justified samples inside 32-bit I2S slots
    int32_t shifted = raw32[i] >> 14;
    if (shifted > 32767) shifted = 32767;
    if (shifted < -32768) shifted = -32768;
    dst[i] = static_cast<int16_t>(shifted);
  }
  return count;
#endif
}

uint32_t computeRms(const int16_t* samples, size_t count) {
  if (!samples || count == 0) return 0;
  uint64_t sumSq = 0;
  for (size_t i = 0; i < count; ++i) {
    int32_t s = samples[i];
    sumSq += static_cast<uint64_t>(s * s);
  }
  double mean = static_cast<double>(sumSq) / static_cast<double>(count);
  return static_cast<uint32_t>(sqrt(mean));
}

void pollHighlightButton() {
#if BUTTON_PIN >= 0
  bool pressedNow = (BUTTON_ACTIVE_LOW != 0)
      ? (digitalRead(BUTTON_PIN) == LOW)
      : (digitalRead(BUTTON_PIN) == HIGH);
  uint32_t now = millis();

  if (g_buttonIsrTriggered || (pressedNow && !g_wasButtonPressed)) {
    g_buttonIsrTriggered = false;
    if ((now - g_lastButtonEdgeMs) >= kButtonDebounceMs) {
      g_lastButtonEdgeMs = now;
      if (!g_chunkHighlighted) {
        g_chunkHighlighted = true;
        Serial.println("[Highlight] Button pressed — current chunk marked is_highlight=true");
        blinkLed(2, 40, 40);
      }
    }
  }
  g_wasButtonPressed = pressedNow;
#endif
}

bool writeAll(WiFiClient& client, const uint8_t* data, size_t len, uint32_t timeoutMs) {
  size_t sent = 0;
  uint32_t lastProgressMs = millis();
  while (sent < len) {
    if (!client.connected()) {
      return false;
    }
    size_t chunk = len - sent;
    if (chunk > 4096) chunk = 4096;
    size_t written = client.write(data + sent, chunk);
    if (written > 0) {
      sent += written;
      lastProgressMs = millis();
    } else {
      if ((millis() - lastProgressMs) >= timeoutMs) {
        return false;
      }
      delay(5);
    }
  }
  return true;
}

String appendFormField(const String& boundary, const char* name, const String& value) {
  return String("--") + boundary +
      "\r\nContent-Disposition: form-data; name=\"" + name + "\"\r\n\r\n" +
      value + "\r\n";
}

bool uploadAudioOnce(
    uint32_t seq,
    const int16_t* pcm,
    size_t sampleCount,
    float durationSec,
    float savedSilenceSec,
    bool isHighlight) {
  if (!ensureWiFiConnected()) return false;

  WiFiClient client;
  client.setTimeout(kUploadTimeoutMs);
  if (!client.connect(ECHOBEAN_HOST, ECHOBEAN_PORT)) {
    Serial.printf("[Upload] TCP connect failed to %s:%d\n", ECHOBEAN_HOST, ECHOBEAN_PORT);
    return false;
  }

  String boundary = String("----EchoBeanESP32_") + String(seq);
  String bodyHead;
  bodyHead.reserve(768);
  bodyHead += appendFormField(boundary, "device_type", "esp32");
  bodyHead += appendFormField(boundary, "device_id", ECHOBEAN_DEVICE_ID);
  bodyHead += appendFormField(boundary, "device_name", ECHOBEAN_DEVICE_NAME);
  bodyHead += appendFormField(boundary, "session_id", g_sessionId);
  bodyHead += appendFormField(boundary, "seq", String(seq));
  bodyHead += appendFormField(boundary, "codec", "pcm16");
  bodyHead += appendFormField(boundary, "sample_rate", String(kSampleRate));
  bodyHead += appendFormField(boundary, "channels", String(kChannels));
  bodyHead += appendFormField(boundary, "duration_sec", String(durationSec, 2));
  bodyHead += appendFormField(boundary, "saved_silence_sec", String(savedSilenceSec, 2));
  bodyHead += appendFormField(boundary, "is_highlight", isHighlight ? "true" : "false");
  bodyHead += appendFormField(boundary, "highlight_note", isHighlight ? "ESP32 hardware button" : "");
  bodyHead += String("--") + boundary +
      "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"chunk.pcm\"\r\n"
      "Content-Type: application/octet-stream\r\n\r\n";

  String bodyTail = String("\r\n--") + boundary + "--\r\n";
  size_t pcmBytes = sampleCount * sizeof(int16_t);
  size_t totalLen = bodyHead.length() + pcmBytes + bodyTail.length();

  String reqHeader = String("POST /api/ingest/audio HTTP/1.1\r\n") +
      "Host: " + ECHOBEAN_HOST + ":" + String(ECHOBEAN_PORT) + "\r\n" +
      "Connection: close\r\n" +
      "Content-Type: multipart/form-data; boundary=" + boundary + "\r\n" +
      "Content-Length: " + String(totalLen) + "\r\n";
  if (strlen(ECHOBEAN_DEVICE_TOKEN) > 0) {
    reqHeader += String("X-Device-Token: ") + ECHOBEAN_DEVICE_TOKEN + "\r\n";
  }
  reqHeader += "\r\n";

  setLed(true);
  bool ok =
      writeAll(client, reinterpret_cast<const uint8_t*>(reqHeader.c_str()), reqHeader.length(), kUploadTimeoutMs) &&
      writeAll(client, reinterpret_cast<const uint8_t*>(bodyHead.c_str()), bodyHead.length(), kUploadTimeoutMs) &&
      writeAll(client, reinterpret_cast<const uint8_t*>(pcm), pcmBytes, kUploadTimeoutMs) &&
      writeAll(client, reinterpret_cast<const uint8_t*>(bodyTail.c_str()), bodyTail.length(), kUploadTimeoutMs);

  if (!ok) {
    setLed(false);
    client.stop();
    Serial.println("[Upload] Failed while streaming multipart body");
    return false;
  }

  uint32_t waitStart = millis();
  while (!client.available() && client.connected() && (millis() - waitStart) < kUploadTimeoutMs) {
    delay(10);
  }
  String statusLine = client.readStringUntil('\n');
  statusLine.trim();
  while (client.available()) {
    client.read();
  }
  client.stop();
  setLed(false);

  int httpStatus = 0;
  int firstSpace = statusLine.indexOf(' ');
  if (firstSpace > 0) {
    httpStatus = statusLine.substring(firstSpace + 1).toInt();
  }
  if (httpStatus >= 200 && httpStatus < 300) {
    Serial.printf("[Upload] seq=%u OK (%d, %.1fs, highlight=%s)\n",
                  static_cast<unsigned>(seq),
                  httpStatus,
                  durationSec,
                  isHighlight ? "true" : "false");
    return true;
  }
  Serial.printf("[Upload] seq=%u failed status='%s'\n",
                static_cast<unsigned>(seq),
                statusLine.c_str());
  return false;
}

bool uploadAudioWithRetry(
    uint32_t seq,
    const int16_t* pcm,
    size_t sampleCount,
    float durationSec,
    float savedSilenceSec,
    bool isHighlight) {
  uint32_t backoffMs = 1000;
  for (uint8_t attempt = 1; attempt <= kMaxUploadRetries; ++attempt) {
    if (uploadAudioOnce(seq, pcm, sampleCount, durationSec, savedSilenceSec, isHighlight)) {
      return true;
    }
    if (attempt < kMaxUploadRetries) {
      Serial.printf("[Upload] Retrying seq=%u in %ums (attempt %u/%u)\n",
                    static_cast<unsigned>(seq),
                    static_cast<unsigned>(backoffMs),
                    static_cast<unsigned>(attempt + 1),
                    static_cast<unsigned>(kMaxUploadRetries));
      delay(backoffMs);
      backoffMs *= 2;
    }
  }
  return false;
}

}  // namespace

void setup() {
  Serial.begin(115200);
  delay(300);
  Serial.printf("\n[EchoBean] Booting %s (fw=%s, device_id=%s)\n",
                ECHOBEAN_BOARD_NAME,
                ECHOBEAN_FIRMWARE_VERSION,
                ECHOBEAN_DEVICE_ID);

#if LED_PIN >= 0
  pinMode(LED_PIN, OUTPUT);
  setLed(false);
#endif

#if BUTTON_PIN >= 0
  pinMode(BUTTON_PIN, BUTTON_ACTIVE_LOW ? INPUT_PULLUP : INPUT_PULLDOWN);
  g_wasButtonPressed = (BUTTON_ACTIVE_LOW != 0)
      ? (digitalRead(BUTTON_PIN) == LOW)
      : (digitalRead(BUTTON_PIN) == HIGH);
  attachInterrupt(
      digitalPinToInterrupt(BUTTON_PIN),
      onButtonInterrupt,
      BUTTON_ACTIVE_LOW ? FALLING : RISING);
#endif

  g_sessionId = makeSessionId();
  Serial.printf("[EchoBean] Session ID: %s\n", g_sessionId.c_str());

  if (!allocateChunkBuffer()) {
    Serial.println("[Fatal] Failed to allocate audio chunk buffer; halting.");
    while (true) {
      blinkLed(3, 120, 120);
      delay(1000);
    }
  }

  if (!initAudioCapture()) {
    Serial.println("[Fatal] Failed to initialize I2S/PDM microphone; halting.");
    while (true) {
      blinkLed(4, 120, 120);
      delay(1000);
    }
  }

  if (ensureWiFiConnected()) {
    registerDevice();
  }
  blinkLed(2, 80, 80);
}

void loop() {
  ensureWiFiConnected();
  maybeSendHeartbeat();

  size_t collected = 0;
  size_t voicedFrames = 0;

  while (collected < g_chunkCapacitySamples) {
    pollHighlightButton();
    size_t remaining = g_chunkCapacitySamples - collected;
    size_t want = (remaining < kFrameSamples) ? remaining : kFrameSamples;
    size_t got = readAudioFrame(g_chunkBuf + collected, want);
    if (got == 0) {
      delay(5);
      continue;
    }
    uint32_t frameRms = computeRms(g_chunkBuf + collected, got);
    if (frameRms >= static_cast<uint32_t>(VAD_RMS_THRESHOLD)) {
      ++voicedFrames;
    }
    collected += got;
  }

  float chunkDurationSec = static_cast<float>(collected) / static_cast<float>(kSampleRate);
  uint32_t chunkRms = computeRms(g_chunkBuf, collected);
  bool hasVoice = (chunkRms >= static_cast<uint32_t>(VAD_RMS_THRESHOLD)) ||
                  (voicedFrames >= kMinVoicedFrames) ||
                  g_chunkHighlighted;

  if (!hasVoice) {
    g_accumulatedSilenceSec += chunkDurationSec;
    Serial.printf("[VAD] Silence skipped (rms=%u < %u, voiced_frames=%u, saved=%.1fs)\n",
                  static_cast<unsigned>(chunkRms),
                  static_cast<unsigned>(VAD_RMS_THRESHOLD),
                  static_cast<unsigned>(voicedFrames),
                  g_accumulatedSilenceSec);
    return;
  }

  uint32_t seq = ++g_seq;
  bool isHighlight = g_chunkHighlighted;
  g_chunkHighlighted = false;

  Serial.printf("[VAD] Voiced chunk seq=%u (rms=%u, voiced_frames=%u, dur=%.1fs)\n",
                static_cast<unsigned>(seq),
                static_cast<unsigned>(chunkRms),
                static_cast<unsigned>(voicedFrames),
                chunkDurationSec);

  if (uploadAudioWithRetry(
          seq,
          g_chunkBuf,
          collected,
          chunkDurationSec,
          g_accumulatedSilenceSec,
          isHighlight)) {
    g_accumulatedSilenceSec = 0.0f;
  } else {
    Serial.printf("[Upload] Dropping seq=%u after retries\n", static_cast<unsigned>(seq));
  }
}
