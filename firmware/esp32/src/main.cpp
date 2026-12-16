#include <Arduino.h>
#include <ESPmDNS.h>
#include <HTTPClient.h>
#include <Preferences.h>
#include <WiFi.h>
#include <driver/i2s.h>
#include <esp_system.h>
#include <ctype.h>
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

#ifndef WIFI_BACKUP_SSID
  #define WIFI_BACKUP_SSID ""
#endif
#ifndef WIFI_BACKUP_PASS
  #define WIFI_BACKUP_PASS ""
#endif
#ifndef ECHOBEAN_FIRMWARE_VERSION
  #define ECHOBEAN_FIRMWARE_VERSION "1.1.0"
#endif
#ifndef ECHOBEAN_DEFAULT_CAPTURE_MODE
  #define ECHOBEAN_DEFAULT_CAPTURE_MODE 0
#endif
#ifndef VAD_RMS_THRESHOLD
  #define VAD_RMS_THRESHOLD 220
#endif
#ifndef VAD_SILENCE_SLICE_MS
  #define VAD_SILENCE_SLICE_MS 1800
#endif
#ifndef CHUNK_SEC
  #define CHUNK_SEC 15
#endif
#ifndef HEARTBEAT_INTERVAL_SEC
  #define HEARTBEAT_INTERVAL_SEC 30
#endif
#ifndef I2S_CHANNEL_FMT
  #define I2S_CHANNEL_FMT I2S_CHANNEL_FMT_ONLY_LEFT
#endif
#ifndef BUTTON_HAS_INTERNAL_PULLUP
  #define BUTTON_HAS_INTERNAL_PULLUP 1
#endif

#if I2S_USE_PDM && !defined(CONFIG_IDF_TARGET_ESP32S3) && !defined(CONFIG_IDF_TARGET_ESP32)
  #error "PDM RX capture is only supported on ESP32-S3 or ESP32 I2S0"
#endif

namespace {

enum CaptureMode : uint8_t {
  CAPTURE_MODE_VAD = 0,     // Hands-Free Energy VAD Auto-Record (slices on silence)
  CAPTURE_MODE_TOGGLE = 1,  // Push/Toggle Record (single-click start/stop)
};

enum ButtonEvent : uint8_t {
  BTN_EVENT_NONE = 0,
  BTN_EVENT_SINGLE_CLICK = 1,
  BTN_EVENT_DOUBLE_CLICK = 2,
  BTN_EVENT_LONG_PRESS = 3,
};

constexpr i2s_port_t kI2sPort = I2S_NUM_0;
constexpr uint32_t kSampleRate = 16000;
constexpr uint16_t kChannels = 1;
constexpr size_t kFrameSamples = 512;       // 32 ms per read at 16 kHz
constexpr uint32_t kFrameMs = 32;
constexpr size_t kPreRollFrames = 8;        // 256 ms pre-roll (~8 KB, safe for 0-PSRAM C3)
constexpr size_t kMinVoicedFrames = 5;      // ~160 ms speech prevents uploading brief clicks
constexpr uint32_t kButtonDebounceMs = 40;
constexpr uint32_t kDoubleClickWindowMs = 420;
constexpr uint32_t kLongPressMs = 900;
constexpr uint32_t kWifiConnectTimeoutMs = 12000;
constexpr uint32_t kWifiRetryIntervalMs = 10000;
constexpr uint32_t kMdnsRetryIntervalMs = 5000;
constexpr uint32_t kUploadTimeoutMs = 20000;
constexpr uint8_t kMaxUploadRetries = 3;
constexpr const char* kPrefsNamespace = "echobean_cfg";

struct RuntimeConfig {
  String wifiSsid;
  String wifiPass;
  String wifiSsid2;
  String wifiPass2;
  String serverHost;
  uint16_t serverPort;
  String pairingToken;
  String deviceName;
  uint8_t captureMode;
};

RuntimeConfig g_cfg;
String g_activeWifiSsid;
String g_resolvedHost;
uint16_t g_resolvedPort = ECHOBEAN_PORT;
bool g_endpointResolved = false;
bool g_mdnsInitialized = false;
uint32_t g_lastMdnsAttemptMs = 0;
bool g_loggedMissingWifi = false;
String g_serialLineBuf;
bool g_serialOverflow = false;

int16_t* g_chunkBuf = nullptr;
size_t g_chunkCapacitySamples = 0;
float g_activeChunkSec = 0.0f;

// Compact pre-roll ring buffer so Hands-Free VAD never clips opening syllables
int16_t g_preRollRing[kPreRollFrames][kFrameSamples];
size_t g_preRollLens[kPreRollFrames] = {};
size_t g_preRollHead = 0;
size_t g_preRollCount = 0;

// Active capture session & buffers
String g_sessionId;
uint32_t g_seq = 0;
bool g_registered = false;
uint32_t g_lastHeartbeatMs = 0;
uint32_t g_lastWifiAttemptMs = 0;
float g_accumulatedSilenceSec = 0.0f;

// Capture state shared across VAD & Toggle modes
bool g_captureActive = false;
size_t g_collectedSamples = 0;
size_t g_voicedFrames = 0;
uint32_t g_trailingSilenceMs = 0;
bool g_chunkHighlighted = false;

// Debounced button state machine (single-click / double-click / long-press)
bool g_btnLastRaw = false;
bool g_btnStable = false;
uint32_t g_btnLastBounceMs = 0;
uint32_t g_btnPressStartMs = 0;
bool g_btnLongPressFired = false;
uint8_t g_btnPendingClicks = 0;
uint32_t g_btnLastReleaseMs = 0;

const char* captureModeName(uint8_t mode) {
  return (mode == CAPTURE_MODE_TOGGLE) ? "toggle" : "vad";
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
  return String("http://") + g_resolvedHost + ":" + String(g_resolvedPort) + path;
}

void attachTokenHeader(HTTPClient& http) {
  if (g_cfg.pairingToken.length() > 0) {
    http.addHeader("X-Device-Token", g_cfg.pairingToken);
  }
}

bool isValidSsid(const String& ssid) {
  return ssid.length() > 0 && ssid != "YOUR_WIFI_SSID";
}

bool hasPrimaryWifi() {
  return isValidSsid(g_cfg.wifiSsid);
}

bool hasBackupWifi() {
  return isValidSsid(g_cfg.wifiSsid2) && g_cfg.wifiSsid2 != g_cfg.wifiSsid;
}

bool hasWifiCreds() {
  return hasPrimaryWifi() || isValidSsid(g_cfg.wifiSsid2);
}

bool isHostAuto() {
  return g_cfg.serverHost.length() == 0 || g_cfg.serverHost.equalsIgnoreCase("auto");
}

void resetPreRoll() {
  g_preRollHead = 0;
  g_preRollCount = 0;
}

void pushPreRollFrame(const int16_t* samples, size_t count) {
  if (!samples || count == 0) return;
  size_t copyCount = (count > kFrameSamples) ? kFrameSamples : count;
  memcpy(g_preRollRing[g_preRollHead], samples, copyCount * sizeof(int16_t));
  g_preRollLens[g_preRollHead] = copyCount;
  g_preRollHead = (g_preRollHead + 1) % kPreRollFrames;
  if (g_preRollCount < kPreRollFrames) {
    ++g_preRollCount;
  }
}

size_t copyPreRollIntoChunk() {
  if (!g_chunkBuf || g_preRollCount == 0) return 0;
  size_t copied = 0;
  size_t startIdx = (g_preRollHead + kPreRollFrames - g_preRollCount) % kPreRollFrames;
  for (size_t i = 0; i < g_preRollCount; ++i) {
    size_t idx = (startIdx + i) % kPreRollFrames;
    size_t len = g_preRollLens[idx];
    if (copied + len > g_chunkCapacitySamples) {
      break;
    }
    memcpy(g_chunkBuf + copied, g_preRollRing[idx], len * sizeof(int16_t));
    copied += len;
  }
  resetPreRoll();
  return copied;
}

void loadRuntimeConfig() {
  String defSsid = String(WIFI_SSID);
  if (defSsid == "YOUR_WIFI_SSID") {
    defSsid = "";
  }
  String defPass = String(WIFI_PASS);
  if (defPass == "YOUR_WIFI_PASSWORD") {
    defPass = "";
  }
  String defSsid2 = String(WIFI_BACKUP_SSID);
  if (defSsid2 == "YOUR_WIFI_SSID") {
    defSsid2 = "";
  }
  String defPass2 = String(WIFI_BACKUP_PASS);
  if (defPass2 == "YOUR_WIFI_PASSWORD") {
    defPass2 = "";
  }
  String defHost = String(ECHOBEAN_HOST);
  defHost.trim();
  if (defHost.length() == 0) {
    defHost = "auto";
  }
  long rawPort = static_cast<long>(ECHOBEAN_PORT);
  uint16_t defPort = (rawPort > 0 && rawPort <= 65535L)
                         ? static_cast<uint16_t>(rawPort)
                         : 8765;
  String defName = String(ECHOBEAN_DEVICE_NAME);
  defName.trim();
  if (defName.length() == 0) {
    defName = "Echooooo DIY 随身豆";
  }

  g_cfg.wifiSsid = defSsid;
  g_cfg.wifiPass = defPass;
  g_cfg.wifiSsid2 = defSsid2;
  g_cfg.wifiPass2 = defPass2;
  g_cfg.serverHost = defHost;
  g_cfg.serverPort = defPort;
  g_cfg.pairingToken = String(ECHOBEAN_DEVICE_TOKEN);
  g_cfg.deviceName = defName;
  g_cfg.captureMode = (ECHOBEAN_DEFAULT_CAPTURE_MODE == 1)
                          ? CAPTURE_MODE_TOGGLE
                          : CAPTURE_MODE_VAD;

  Preferences prefs;
  if (prefs.begin(kPrefsNamespace, true)) {
    if (prefs.isKey("wifi_ssid")) {
      String s = prefs.getString("wifi_ssid", "");
      if (isValidSsid(s)) {
        g_cfg.wifiSsid = s;
      }
    }
    if (prefs.isKey("wifi_pass")) {
      g_cfg.wifiPass = prefs.getString("wifi_pass", "");
    }
    if (prefs.isKey("wifi_ssid2")) {
      String s2 = prefs.getString("wifi_ssid2", "");
      if (s2 != "YOUR_WIFI_SSID") {
        g_cfg.wifiSsid2 = s2;
      }
    }
    if (prefs.isKey("wifi_pass2")) {
      g_cfg.wifiPass2 = prefs.getString("wifi_pass2", "");
    }
    if (prefs.isKey("server_host")) {
      String h = prefs.getString("server_host", "");
      h.trim();
      g_cfg.serverHost = h.length() > 0 ? h : String("auto");
    }
    if (prefs.isKey("server_port")) {
      uint16_t p = prefs.getUShort("server_port", g_cfg.serverPort);
      if (p > 0) {
        g_cfg.serverPort = p;
      }
    }
    if (prefs.isKey("pairing_token")) {
      g_cfg.pairingToken = prefs.getString("pairing_token", "");
    }
    if (prefs.isKey("device_name")) {
      String n = prefs.getString("device_name", "");
      n.trim();
      if (n.length() > 0) {
        g_cfg.deviceName = n;
      }
    }
    if (prefs.isKey("capture_mode")) {
      uint8_t m = prefs.getUChar("capture_mode", g_cfg.captureMode);
      g_cfg.captureMode = (m == CAPTURE_MODE_TOGGLE)
                              ? CAPTURE_MODE_TOGGLE
                              : CAPTURE_MODE_VAD;
    }
    prefs.end();
  }

  g_resolvedPort = g_cfg.serverPort > 0 ? g_cfg.serverPort : 8765;
  if (!isHostAuto()) {
    g_resolvedHost = g_cfg.serverHost;
    g_endpointResolved = true;
  } else {
    g_resolvedHost = "";
    g_endpointResolved = false;
  }
}

bool saveRuntimeConfig(const RuntimeConfig& nextCfg) {
  Preferences prefs;
  if (!prefs.begin(kPrefsNamespace, false)) {
    return false;
  }
  String host = nextCfg.serverHost;
  host.trim();
  if (host.length() == 0) {
    host = "auto";
  }
  uint16_t port = nextCfg.serverPort > 0 ? nextCfg.serverPort : 8765;
  String name = nextCfg.deviceName;
  name.trim();
  if (name.length() == 0) {
    name = String(ECHOBEAN_DEVICE_NAME);
  }
  uint8_t mode = (nextCfg.captureMode == CAPTURE_MODE_TOGGLE)
                     ? CAPTURE_MODE_TOGGLE
                     : CAPTURE_MODE_VAD;

  prefs.putString("wifi_ssid", nextCfg.wifiSsid);
  prefs.putString("wifi_pass", nextCfg.wifiPass);
  prefs.putString("wifi_ssid2", nextCfg.wifiSsid2);
  prefs.putString("wifi_pass2", nextCfg.wifiPass2);
  prefs.putString("server_host", host);
  prefs.putUShort("server_port", port);
  prefs.putString("pairing_token", nextCfg.pairingToken);
  prefs.putString("device_name", name);
  prefs.putUChar("capture_mode", mode);
  prefs.end();
  return true;
}

void saveCaptureModeToNvs(uint8_t mode) {
  Preferences prefs;
  if (prefs.begin(kPrefsNamespace, false)) {
    prefs.putUChar("capture_mode", mode);
    prefs.end();
  }
}

const char* skipJsonWs(const char* p) {
  while (p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) {
    ++p;
  }
  return p;
}

const char* findTopLevelJsonValue(const char* json, const char* key) {
  if (!json || !key || key[0] == '\0') {
    return nullptr;
  }
  size_t keyLen = strlen(key);
  int depth = 0;
  const char* p = json;
  while (*p != '\0') {
    if (*p == '{' || *p == '[') {
      ++depth;
      ++p;
    } else if (*p == '}' || *p == ']') {
      if (depth > 0) --depth;
      ++p;
    } else if (*p == '"') {
      ++p;
      const char* start = p;
      bool hasEscape = false;
      while (*p != '\0' && *p != '"') {
        if (*p == '\\' && p[1] != '\0') {
          hasEscape = true;
          p += 2;
        } else {
          ++p;
        }
      }
      size_t tokLen = static_cast<size_t>(p - start);
      if (*p == '"') ++p;
      if (depth == 1 && !hasEscape && tokLen == keyLen && strncmp(start, key, keyLen) == 0) {
        const char* after = skipJsonWs(p);
        if (*after == ':') {
          return skipJsonWs(after + 1);
        }
      }
    } else {
      ++p;
    }
  }
  return nullptr;
}

int hexNibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

bool parseJsonString(const char* json, const char* key, String& out) {
  out = "";
  const char* val = findTopLevelJsonValue(json, key);
  if (!val || *val != '"') {
    return false;
  }
  ++val;
  while (*val != '\0' && *val != '"') {
    if (*val == '\\' && val[1] != '\0') {
      char esc = val[1];
      if (esc == 'u' &&
          isxdigit(static_cast<unsigned char>(val[2])) &&
          isxdigit(static_cast<unsigned char>(val[3])) &&
          isxdigit(static_cast<unsigned char>(val[4])) &&
          isxdigit(static_cast<unsigned char>(val[5]))) {
        uint32_t cp = 0;
        for (int k = 0; k < 4; ++k) {
          cp = (cp << 4) | static_cast<uint32_t>(hexNibble(val[2 + k]));
        }
        if (cp > 0 && cp < 0x80U) {
          out += static_cast<char>(cp);
        } else if (cp >= 0x80U && cp <= 0x7FFU) {
          out += static_cast<char>(0xC0U | (cp >> 6));
          out += static_cast<char>(0x80U | (cp & 0x3FU));
        } else if (cp >= 0x800U) {
          out += static_cast<char>(0xE0U | (cp >> 12));
          out += static_cast<char>(0x80U | ((cp >> 6) & 0x3FU));
          out += static_cast<char>(0x80U | (cp & 0x3FU));
        }
        val += 6;
        continue;
      }
      if (esc == 'n') out += '\n';
      else if (esc == 'r') out += '\r';
      else if (esc == 't') out += '\t';
      else if (esc == 'b') out += '\b';
      else if (esc == 'f') out += '\f';
      else out += esc;
      val += 2;
    } else {
      out += *val;
      ++val;
    }
  }
  if (*val != '"') {
    out = "";
    return false;
  }
  return true;
}

bool parseJsonUInt16(const char* json, const char* key, uint16_t& out) {
  const char* val = findTopLevelJsonValue(json, key);
  if (!val) return false;
  bool quoted = false;
  if (*val == '"') {
    quoted = true;
    ++val;
  }
  if (!isdigit(static_cast<unsigned char>(*val))) {
    return false;
  }
  char* endPtr = nullptr;
  unsigned long parsed = strtoul(val, &endPtr, 10);
  if (endPtr == val || parsed > 65535UL) {
    return false;
  }
  if (quoted) {
    if (*endPtr != '"') return false;
  } else {
    char after = *endPtr;
    if (after != '\0' && after != ',' && after != '}' && after != ']' &&
        !isspace(static_cast<unsigned char>(after))) {
      return false;
    }
  }
  out = static_cast<uint16_t>(parsed);
  return true;
}

void handleSerialProvisioningLine(const String& rawLine) {
  String line = rawLine;
  line.trim();
  if (line.length() == 0) {
    return;
  }

  if (line == "ECHOBEAN_INFO" ||
      (line.startsWith("ECHOBEAN_INFO") &&
       (line.length() == 13 || isspace(static_cast<unsigned char>(line[13]))))) {
    String reply = String("ECHOBEAN_INFO_ACK {\"ok\":true,\"board\":\"") +
                   jsonEscape(ECHOBEAN_BOARD_NAME) + "\"," +
                   "\"device_id\":\"" + jsonEscape(ECHOBEAN_DEVICE_ID) + "\"," +
                   "\"firmware\":\"" + jsonEscape(ECHOBEAN_FIRMWARE_VERSION) + "\"," +
                   "\"mdns\":true," +
                   "\"has_wifi\":" + String(hasWifiCreds() ? "true" : "false") + "," +
                   "\"has_backup_wifi\":" + String(hasBackupWifi() ? "true" : "false") + "," +
                   "\"mode\":\"" + captureModeName(g_cfg.captureMode) + "\"}";
    Serial.println(reply);
    Serial.flush();
    return;
  }

  if (line.startsWith("ECHOBEAN_PROV") &&
      (line.length() == 13 || isspace(static_cast<unsigned char>(line[13])))) {
    const char* json = skipJsonWs(line.c_str() + 13);
    if (*json != '{') {
      Serial.println("ECHOBEAN_PROV_ACK {\"ok\":false,\"error\":\"invalid_json\"}");
      Serial.flush();
      return;
    }

    RuntimeConfig nextCfg = g_cfg;  // preserve backup Wi-Fi & mode if omitted by Mac client
    nextCfg.wifiSsid = "";
    nextCfg.wifiPass = "";
    parseJsonString(json, "ssid", nextCfg.wifiSsid);
    parseJsonString(json, "pass", nextCfg.wifiPass);

    // Optional backup Wi-Fi / phone hotspot fields
    String backupSsid;
    if (parseJsonString(json, "ssid2", backupSsid)) {
      backupSsid.trim();
      nextCfg.wifiSsid2 = backupSsid;
    }
    String backupPass;
    if (parseJsonString(json, "pass2", backupPass)) {
      nextCfg.wifiPass2 = backupPass;
    }

    if (!parseJsonString(json, "host", nextCfg.serverHost)) {
      nextCfg.serverHost = "";
    }
    nextCfg.serverHost.trim();
    if (nextCfg.serverHost.length() == 0) {
      nextCfg.serverHost = "auto";
    }

    uint16_t parsedPort = 0;
    if (parseJsonUInt16(json, "port", parsedPort) && parsedPort > 0) {
      nextCfg.serverPort = parsedPort;
    } else {
      long rawDefaultPort = static_cast<long>(ECHOBEAN_PORT);
      nextCfg.serverPort = (rawDefaultPort > 0 && rawDefaultPort <= 65535L)
                               ? static_cast<uint16_t>(rawDefaultPort)
                               : 8765;
    }

    String parsedToken;
    if (parseJsonString(json, "token", parsedToken)) {
      nextCfg.pairingToken = parsedToken;
    } else {
      nextCfg.pairingToken = "";
    }

    String parsedName;
    if (parseJsonString(json, "name", parsedName)) {
      parsedName.trim();
      if (parsedName.length() > 0) {
        nextCfg.deviceName = parsedName;
      }
    }
    if (nextCfg.deviceName.length() == 0) {
      nextCfg.deviceName = String(ECHOBEAN_DEVICE_NAME);
    }

    // Optional capture mode override ("vad" | "toggle")
    String parsedMode;
    if (parseJsonString(json, "mode", parsedMode)) {
      parsedMode.trim();
      if (parsedMode.equalsIgnoreCase("toggle") || parsedMode == "1") {
        nextCfg.captureMode = CAPTURE_MODE_TOGGLE;
      } else if (parsedMode.equalsIgnoreCase("vad") || parsedMode == "0") {
        nextCfg.captureMode = CAPTURE_MODE_VAD;
      }
    }

    if (!isValidSsid(nextCfg.wifiSsid)) {
      Serial.println("ECHOBEAN_PROV_ACK {\"ok\":false,\"error\":\"missing_ssid\"}");
      Serial.flush();
      return;
    }

    if (!saveRuntimeConfig(nextCfg)) {
      Serial.println("ECHOBEAN_PROV_ACK {\"ok\":false,\"error\":\"nvs_save_failed\"}");
      Serial.flush();
      return;
    }

    g_cfg = nextCfg;
    String reply = String("ECHOBEAN_PROV_ACK {\"ok\":true,\"saved\":true,\"rebooting\":true,\"host\":\"") +
                   jsonEscape(nextCfg.serverHost.c_str()) + "\",\"mode\":\"" +
                   captureModeName(nextCfg.captureMode) + "\"}";
    Serial.println(reply);
    Serial.flush();
    delay(400);
    ESP.restart();
  }
}

void pollSerialProvisioning() {
  while (Serial.available() > 0) {
    char c = static_cast<char>(Serial.read());
    if (c == '\r') {
      continue;
    }
    if (c == '\n') {
      if (g_serialLineBuf.length() > 0 && !g_serialOverflow) {
        handleSerialProvisioningLine(g_serialLineBuf);
      }
      g_serialLineBuf = "";
      g_serialOverflow = false;
    } else if (!g_serialOverflow) {
      if (g_serialLineBuf.length() < 640) {
        g_serialLineBuf += c;
      } else {
        g_serialOverflow = true;
      }
    }
  }
}

void delayWithSerial(uint32_t ms) {
  uint32_t start = millis();
  while ((millis() - start) < ms) {
    pollSerialProvisioning();
    uint32_t elapsed = millis() - start;
    uint32_t remain = (ms > elapsed) ? (ms - elapsed) : 0;
    delay(remain > 25 ? 25 : remain);
  }
}

bool ensureMdnsInitialized() {
  if (WiFi.status() != WL_CONNECTED) {
    return false;
  }
  if (g_mdnsInitialized) {
    return true;
  }
  String mdnsHost = "echobean-";
  for (size_t i = 0; ECHOBEAN_DEVICE_ID[i] != '\0' && mdnsHost.length() < 32; ++i) {
    char c = static_cast<char>(tolower(static_cast<unsigned char>(ECHOBEAN_DEVICE_ID[i])));
    if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
      mdnsHost += c;
    }
  }
  if (mdnsHost.length() <= 9) {
    mdnsHost = "echobean-esp32";
  }
  if (MDNS.begin(mdnsHost.c_str())) {
    g_mdnsInitialized = true;
    Serial.printf("[mDNS] Started responder as %s.local\n", mdnsHost.c_str());
    return true;
  }
  Serial.println("[mDNS] MDNS.begin failed");
  return false;
}

bool resolveServerEndpoint(bool force = false) {
  if (!isHostAuto()) {
    g_resolvedHost = g_cfg.serverHost;
    g_resolvedPort = g_cfg.serverPort > 0 ? g_cfg.serverPort : 8765;
    g_endpointResolved = true;
    return true;
  }
  if (g_endpointResolved && !force) {
    return true;
  }
  if (WiFi.status() != WL_CONNECTED) {
    return false;
  }
  uint32_t now = millis();
  if (!force && g_lastMdnsAttemptMs != 0 && (now - g_lastMdnsAttemptMs) < kMdnsRetryIntervalMs) {
    return false;
  }
  g_lastMdnsAttemptMs = now;
  if (!ensureMdnsInitialized()) {
    return false;
  }

  Serial.println("[mDNS] Querying _echobean._tcp.local...");
  int n = MDNS.queryService("echobean", "tcp");
  if (n > 0) {
    for (int i = 0; i < n; ++i) {
      IPAddress ip = MDNS.IP(i);
      if (ip[0] == 0 && ip[1] == 0 && ip[2] == 0 && ip[3] == 0) {
        continue;
      }
      g_resolvedHost = ip.toString();
      uint16_t port = MDNS.port(i);
      g_resolvedPort = (port > 0) ? port : (g_cfg.serverPort > 0 ? g_cfg.serverPort : 8765);
      g_endpointResolved = true;
      Serial.printf("[mDNS] Discovered Mac backend -> %s:%u\n",
                    g_resolvedHost.c_str(),
                    static_cast<unsigned>(g_resolvedPort));
      return true;
    }
  }
  Serial.println("[mDNS] _echobean._tcp service not found yet.");
  return false;
}

void invalidateEndpointIfAuto() {
  if (isHostAuto()) {
    g_endpointResolved = false;
    g_registered = false;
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

bool connectSingleWifi(const String& ssid, const String& pass, const char* label) {
  if (!isValidSsid(ssid)) {
    return false;
  }
  Serial.printf("[WiFi] Connecting to %s SSID '%s'...\n", label, ssid.c_str());
  WiFi.disconnect(false, false);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  WiFi.begin(ssid.c_str(), pass.c_str());

  uint32_t start = millis();
  while (WiFi.status() != WL_CONNECTED && (millis() - start) < kWifiConnectTimeoutMs) {
    pollSerialProvisioning();
    setLed(((millis() / 150) % 2) == 0);
    delay(25);
  }
  setLed(false);

  if (WiFi.status() == WL_CONNECTED) {
    g_activeWifiSsid = ssid;
    Serial.printf("[WiFi] Connected (%s: %s), IP=%s, RSSI=%d dBm\n",
                  label,
                  ssid.c_str(),
                  WiFi.localIP().toString().c_str(),
                  WiFi.RSSI());
    resolveServerEndpoint(true);
    return true;
  }
  Serial.printf("[WiFi] %s SSID '%s' timed out.\n", label, ssid.c_str());
  return false;
}

bool ensureWiFiConnected() {
  pollSerialProvisioning();
  if (!hasWifiCreds()) {
    if (!g_loggedMissingWifi) {
      g_loggedMissingWifi = true;
      Serial.println("[WiFi] No Wi-Fi SSID configured yet; waiting for USB serial pairing (ECHOBEAN_PROV)...");
    }
    return false;
  }
  if (WiFi.status() == WL_CONNECTED) {
    return true;
  }
  uint32_t now = millis();
  if (g_lastWifiAttemptMs != 0 && (now - g_lastWifiAttemptMs) < kWifiRetryIntervalMs) {
    return false;
  }
  g_lastWifiAttemptMs = now;

  if (hasPrimaryWifi() && connectSingleWifi(g_cfg.wifiSsid, g_cfg.wifiPass, "primary")) {
    return true;
  }
  if (isValidSsid(g_cfg.wifiSsid2) && g_cfg.wifiSsid2 != g_cfg.wifiSsid) {
    if (connectSingleWifi(g_cfg.wifiSsid2, g_cfg.wifiPass2, "backup")) {
      return true;
    }
  }
  return false;
}

bool registerDevice() {
  if (WiFi.status() != WL_CONNECTED) return false;
  if (!resolveServerEndpoint()) return false;

  HTTPClient http;
  http.setTimeout(5000);
  if (!http.begin(makeServerUrl("/api/devices/register"))) {
    invalidateEndpointIfAuto();
    return false;
  }
  http.addHeader("Content-Type", "application/json");
  attachTokenHeader(http);

  String ipStr = WiFi.localIP().toString();
  String payload = String("{") +
      "\"device_id\":\"" + jsonEscape(ECHOBEAN_DEVICE_ID) + "\"," +
      "\"vendor\":\"esp32\"," +
      "\"device_name\":\"" + jsonEscape(g_cfg.deviceName.c_str()) + "\"," +
      "\"firmware_version\":\"" + jsonEscape(ECHOBEAN_FIRMWARE_VERSION) + "\"," +
      "\"battery_pct\":null," +
      "\"storage_free_mb\":" + String(getFreeMemoryMb(), 2) + "," +
      "\"transport\":\"wifi\"," +
      "\"ip_address\":\"" + jsonEscape(ipStr.c_str()) + "\"," +
      "\"metadata\":{" +
        "\"board\":\"" + jsonEscape(ECHOBEAN_BOARD_NAME) + "\"," +
        "\"pdm\":" + String(I2S_USE_PDM ? "true" : "false") + "," +
        "\"chunk_sec\":" + String(g_activeChunkSec, 1) + "," +
        "\"capture_mode\":\"" + captureModeName(g_cfg.captureMode) + "\"," +
        "\"wifi_ssid\":\"" + jsonEscape(g_activeWifiSsid.c_str()) + "\"" +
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
  if (code <= 0 || code >= 500) {
    invalidateEndpointIfAuto();
  }
  return false;
}

void maybeSendHeartbeat() {
  if (WiFi.status() != WL_CONNECTED) return;
  if (!resolveServerEndpoint()) return;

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
    invalidateEndpointIfAuto();
    return;
  }
  http.addHeader("Content-Type", "application/json");
  attachTokenHeader(http);

  String ipStr = WiFi.localIP().toString();
  String payload = String("{") +
      "\"battery_pct\":null," +
      "\"storage_free_mb\":" + String(getFreeMemoryMb(), 2) + "," +
      "\"firmware_version\":\"" + jsonEscape(ECHOBEAN_FIRMWARE_VERSION) + "\"," +
      "\"device_name\":\"" + jsonEscape(g_cfg.deviceName.c_str()) + "\"," +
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
  } else if (code <= 0) {
    Serial.printf("[Device] Heartbeat transport failure (%d); refreshing endpoint...\n", code);
    invalidateEndpointIfAuto();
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
  cfg.channel_format = I2S_CHANNEL_FMT;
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

  // Fallback for non-PSRAM boards (ESP32-C3 SuperMini / Atom Echo / WROOM-32):
  // reserve 72 KB for WiFi/TLS/HTTP stack.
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

bool readButtonPressed() {
#if BUTTON_PIN >= 0
  return (BUTTON_ACTIVE_LOW != 0)
      ? (digitalRead(BUTTON_PIN) == LOW)
      : (digitalRead(BUTTON_PIN) == HIGH);
#else
  return false;
#endif
}

ButtonEvent pollButtonEvent() {
#if BUTTON_PIN < 0
  return BTN_EVENT_NONE;
#else
  uint32_t now = millis();
  bool raw = readButtonPressed();

  if (raw != g_btnLastRaw) {
    g_btnLastRaw = raw;
    g_btnLastBounceMs = now;
  }

  if ((now - g_btnLastBounceMs) >= kButtonDebounceMs && raw != g_btnStable) {
    g_btnStable = raw;
    if (g_btnStable) {
      g_btnPressStartMs = now;
      g_btnLongPressFired = false;
    } else {
      if (!g_btnLongPressFired) {
        if (g_btnPendingClicks == 1 && (now - g_btnLastReleaseMs) <= kDoubleClickWindowMs) {
          g_btnPendingClicks = 0;
          return BTN_EVENT_DOUBLE_CLICK;
        }
        g_btnPendingClicks = 1;
        g_btnLastReleaseMs = now;
      }
    }
  }

  if (g_btnStable && !g_btnLongPressFired && (now - g_btnPressStartMs) >= kLongPressMs) {
    g_btnLongPressFired = true;
    g_btnPendingClicks = 0;
    return BTN_EVENT_LONG_PRESS;
  }

  if (g_btnPendingClicks == 1 && !g_btnStable &&
      (now - g_btnLastReleaseMs) > kDoubleClickWindowMs) {
    g_btnPendingClicks = 0;
    return BTN_EVENT_SINGLE_CLICK;
  }

  return BTN_EVENT_NONE;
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
  if (!resolveServerEndpoint()) return false;

  WiFiClient client;
  client.setTimeout(kUploadTimeoutMs);
  if (!client.connect(g_resolvedHost.c_str(), g_resolvedPort)) {
    Serial.printf("[Upload] TCP connect failed to %s:%u\n",
                  g_resolvedHost.c_str(),
                  static_cast<unsigned>(g_resolvedPort));
    invalidateEndpointIfAuto();
    return false;
  }

  String boundary = String("----EchoBeanESP32_") + String(seq);
  String bodyHead;
  bodyHead.reserve(768);
  bodyHead += appendFormField(boundary, "device_type", "esp32");
  bodyHead += appendFormField(boundary, "device_id", ECHOBEAN_DEVICE_ID);
  bodyHead += appendFormField(boundary, "device_name", g_cfg.deviceName);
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
      "Host: " + g_resolvedHost + ":" + String(g_resolvedPort) + "\r\n" +
      "Connection: close\r\n" +
      "Content-Type: multipart/form-data; boundary=" + boundary + "\r\n" +
      "Content-Length: " + String(totalLen) + "\r\n";
  if (g_cfg.pairingToken.length() > 0) {
    reqHeader += String("X-Device-Token: ") + g_cfg.pairingToken + "\r\n";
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
    invalidateEndpointIfAuto();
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
    Serial.printf("[Upload] seq=%u OK (%d, %.1fs, mode=%s, highlight=%s)\n",
                  static_cast<unsigned>(seq),
                  httpStatus,
                  durationSec,
                  captureModeName(g_cfg.captureMode),
                  isHighlight ? "true" : "false");
    return true;
  }
  Serial.printf("[Upload] seq=%u failed status='%s'\n",
                static_cast<unsigned>(seq),
                statusLine.c_str());
  if (httpStatus == 0 || httpStatus >= 500) {
    invalidateEndpointIfAuto();
  }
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
      delayWithSerial(backoffMs);
      backoffMs *= 2;
    }
  }
  return false;
}

void flushCurrentChunk(bool requireVoiceGate, const char* reason) {
  if (g_collectedSamples < kFrameSamples) {
    g_collectedSamples = 0;
    g_voicedFrames = 0;
    g_trailingSilenceMs = 0;
    return;
  }

  float chunkDurationSec = static_cast<float>(g_collectedSamples) / static_cast<float>(kSampleRate);
  uint32_t chunkRms = computeRms(g_chunkBuf, g_collectedSamples);

  if (requireVoiceGate) {
    bool hasVoice = (g_voicedFrames >= kMinVoicedFrames) ||
                    (chunkRms >= static_cast<uint32_t>(VAD_RMS_THRESHOLD)) ||
                    g_chunkHighlighted;
    if (!hasVoice) {
      g_accumulatedSilenceSec += chunkDurationSec;
      Serial.printf("[VAD] Brief noise skipped (rms=%u, voiced=%u, dur=%.2fs)\n",
                    static_cast<unsigned>(chunkRms),
                    static_cast<unsigned>(g_voicedFrames),
                    chunkDurationSec);
      g_collectedSamples = 0;
      g_voicedFrames = 0;
      g_trailingSilenceMs = 0;
      return;
    }
  }

  uint32_t seq = ++g_seq;
  bool isHighlight = g_chunkHighlighted;
  g_chunkHighlighted = false;

  Serial.printf("[Capture] Flushing seq=%u (%s, rms=%u, voiced=%u, dur=%.1fs)\n",
                static_cast<unsigned>(seq),
                reason,
                static_cast<unsigned>(chunkRms),
                static_cast<unsigned>(g_voicedFrames),
                chunkDurationSec);

  if (uploadAudioWithRetry(
          seq,
          g_chunkBuf,
          g_collectedSamples,
          chunkDurationSec,
          g_accumulatedSilenceSec,
          isHighlight)) {
    g_accumulatedSilenceSec = 0.0f;
  } else {
    Serial.printf("[Upload] Dropping seq=%u after retries\n", static_cast<unsigned>(seq));
  }

  g_collectedSamples = 0;
  g_voicedFrames = 0;
  g_trailingSilenceMs = 0;
}

void toggleHackerCaptureMode() {
  // Flush any buffered speech before switching mode
  if (g_captureActive && g_collectedSamples >= kFrameSamples) {
    bool gate = (g_cfg.captureMode == CAPTURE_MODE_VAD);
    flushCurrentChunk(gate, "mode_switch");
  }

  g_captureActive = false;
  g_collectedSamples = 0;
  g_voicedFrames = 0;
  g_trailingSilenceMs = 0;
  resetPreRoll();

  g_cfg.captureMode = (g_cfg.captureMode == CAPTURE_MODE_VAD)
                          ? CAPTURE_MODE_TOGGLE
                          : CAPTURE_MODE_VAD;
  saveCaptureModeToNvs(g_cfg.captureMode);

  Serial.printf("[Mode] Switched hacker mode -> %s (persisted to NVS)\n",
                captureModeName(g_cfg.captureMode));

  if (g_cfg.captureMode == CAPTURE_MODE_VAD) {
    // 3 quick blinks = Hands-Free VAD Auto-Record
    blinkLed(3, 55, 55);
  } else {
    // 1 long blink = Push/Toggle Record
    blinkLed(1, 300, 60);
  }
  setLed(false);
}

void handleButtonEvent(ButtonEvent ev) {
  if (ev == BTN_EVENT_NONE) {
    return;
  }
  if (ev == BTN_EVENT_DOUBLE_CLICK) {
    toggleHackerCaptureMode();
    return;
  }

  if (g_cfg.captureMode == CAPTURE_MODE_TOGGLE) {
    if (ev == BTN_EVENT_SINGLE_CLICK) {
      if (!g_captureActive) {
        g_captureActive = true;
        g_collectedSamples = 0;
        g_voicedFrames = 0;
        g_trailingSilenceMs = 0;
        i2s_zero_dma_buffer(kI2sPort);
        setLed(true);
        Serial.println("[Toggle] Recording STARTED (single-click to stop & upload, long-press to highlight)");
      } else {
        g_captureActive = false;
        setLed(false);
        Serial.println("[Toggle] Recording STOPPED -> uploading...");
        flushCurrentChunk(false, "toggle_stop");
      }
    } else if (ev == BTN_EVENT_LONG_PRESS) {
      g_chunkHighlighted = true;
      Serial.println("[Highlight] Long-press — current chunk marked is_highlight=true");
      blinkLed(2, 40, 40);
      setLed(g_captureActive);
    }
  } else {
    // CAPTURE_MODE_VAD: single-click marks highlight, long-press forces immediate flush + highlight
    if (ev == BTN_EVENT_SINGLE_CLICK) {
      g_chunkHighlighted = true;
      Serial.println("[Highlight] Single-click — current/next VAD chunk marked is_highlight=true");
      blinkLed(2, 40, 40);
      setLed(g_captureActive);
    } else if (ev == BTN_EVENT_LONG_PRESS) {
      g_chunkHighlighted = true;
      Serial.println("[Highlight] Long-press — forcing immediate VAD flush with highlight");
      if (g_captureActive && g_collectedSamples >= kFrameSamples) {
        flushCurrentChunk(false, "vad_long_press");
        g_captureActive = false;
        setLed(false);
      }
    }
  }
}

void stepVadAutoRecord() {
  static int16_t frameBuf[kFrameSamples];
  size_t got = readAudioFrame(frameBuf, kFrameSamples);
  if (got == 0) {
    delay(5);
    return;
  }

  uint32_t frameRms = computeRms(frameBuf, got);
  bool frameVoiced = (frameRms >= static_cast<uint32_t>(VAD_RMS_THRESHOLD));
  uint32_t frameMs = static_cast<uint32_t>((got * 1000UL) / kSampleRate);
  if (frameMs == 0) frameMs = kFrameMs;

  if (!g_captureActive) {
    if (frameVoiced) {
      g_captureActive = true;
      g_collectedSamples = copyPreRollIntoChunk();
      g_voicedFrames = 1;
      g_trailingSilenceMs = 0;
      setLed(true);
      Serial.printf("[VAD] Speech onset detected (rms=%u >= %u, pre_roll=%u samples)\n",
                    static_cast<unsigned>(frameRms),
                    static_cast<unsigned>(VAD_RMS_THRESHOLD),
                    static_cast<unsigned>(g_collectedSamples));
      if (g_collectedSamples + got <= g_chunkCapacitySamples) {
        memcpy(g_chunkBuf + g_collectedSamples, frameBuf, got * sizeof(int16_t));
        g_collectedSamples += got;
      }
    } else {
      pushPreRollFrame(frameBuf, got);
      g_accumulatedSilenceSec += static_cast<float>(got) / static_cast<float>(kSampleRate);
    }
    return;
  }

  // Active VAD capture
  if (g_collectedSamples + got > g_chunkCapacitySamples) {
    flushCurrentChunk(true, "vad_chunk_full");
    // Stay active if speaker is still talking
    if (frameVoiced) {
      memcpy(g_chunkBuf, frameBuf, got * sizeof(int16_t));
      g_collectedSamples = got;
      g_voicedFrames = 1;
      g_trailingSilenceMs = 0;
      setLed(true);
    } else {
      g_captureActive = false;
      setLed(false);
      pushPreRollFrame(frameBuf, got);
    }
    return;
  }

  memcpy(g_chunkBuf + g_collectedSamples, frameBuf, got * sizeof(int16_t));
  g_collectedSamples += got;

  if (frameVoiced) {
    ++g_voicedFrames;
    g_trailingSilenceMs = 0;
  } else {
    g_trailingSilenceMs += frameMs;
  }

  if (g_trailingSilenceMs >= static_cast<uint32_t>(VAD_SILENCE_SLICE_MS)) {
    g_captureActive = false;
    setLed(false);
    flushCurrentChunk(true, "vad_silence_slice");
  }
}

void stepToggleRecord() {
  if (!g_captureActive) {
    delay(20);
    return;
  }

  size_t remaining = g_chunkCapacitySamples - g_collectedSamples;
  if (remaining < kFrameSamples) {
    flushCurrentChunk(false, "toggle_chunk_full");
    setLed(true);
    return;
  }

  size_t got = readAudioFrame(g_chunkBuf + g_collectedSamples, kFrameSamples);
  if (got == 0) {
    delay(5);
    return;
  }
  uint32_t frameRms = computeRms(g_chunkBuf + g_collectedSamples, got);
  if (frameRms >= static_cast<uint32_t>(VAD_RMS_THRESHOLD)) {
    ++g_voicedFrames;
  }
  g_collectedSamples += got;
}

}  // namespace

void setup() {
  Serial.begin(115200);
  delay(300);
  Serial.printf("\n[Echooooo] Booting %s (fw=%s, device_id=%s)\n",
                ECHOBEAN_BOARD_NAME,
                ECHOBEAN_FIRMWARE_VERSION,
                ECHOBEAN_DEVICE_ID);

#if LED_PIN >= 0
  pinMode(LED_PIN, OUTPUT);
  setLed(false);
#endif

#if BUTTON_PIN >= 0
#if BUTTON_HAS_INTERNAL_PULLUP
  pinMode(BUTTON_PIN, BUTTON_ACTIVE_LOW ? INPUT_PULLUP : INPUT_PULLDOWN);
#else
  pinMode(BUTTON_PIN, INPUT);
#endif
  g_btnLastRaw = readButtonPressed();
  g_btnStable = g_btnLastRaw;
  g_btnLastBounceMs = millis();
#endif

  loadRuntimeConfig();
  pollSerialProvisioning();

  g_sessionId = makeSessionId();
  Serial.printf("[Echooooo] Session=%s host=%s:%u mode=%s backup_wifi=%s\n",
                g_sessionId.c_str(),
                g_cfg.serverHost.c_str(),
                static_cast<unsigned>(g_cfg.serverPort),
                captureModeName(g_cfg.captureMode),
                hasBackupWifi() ? "yes" : "no");

  if (!allocateChunkBuffer()) {
    Serial.println("[Fatal] Failed to allocate audio chunk buffer; halting (USB serial pairing remains active).");
    while (true) {
      blinkLed(3, 120, 120);
      delayWithSerial(1000);
    }
  }

  if (!initAudioCapture()) {
    Serial.println("[Fatal] Failed to initialize I2S/PDM microphone; halting (USB serial pairing remains active).");
    while (true) {
      blinkLed(4, 120, 120);
      delayWithSerial(1000);
    }
  }

  if (ensureWiFiConnected()) {
    registerDevice();
  }
  blinkLed(2, 80, 80);
}

void loop() {
  pollSerialProvisioning();
  handleButtonEvent(pollButtonEvent());

  if (!hasWifiCreds()) {
    delayWithSerial(40);
    return;
  }

  if (!g_captureActive) {
    ensureWiFiConnected();
    maybeSendHeartbeat();
  }

  if (g_cfg.captureMode == CAPTURE_MODE_TOGGLE) {
    stepToggleRecord();
  } else {
    stepVadAutoRecord();
  }
}
