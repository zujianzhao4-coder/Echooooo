#include <Arduino.h>
#include <DNSServer.h>
#include <ESPmDNS.h>
#include <HTTPClient.h>
#include <Preferences.h>
#include <WebServer.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <driver/i2s.h>
#include <esp_system.h>
#include <ctype.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "board_presets.h"

/* Use relative paths so Xtensa ESP-IDF's own system config.h is never shadowed in. */
#if __has_include("../include/config.h")
  #include "../include/config.h"
#elif __has_include("./config.h")
  #include "./config.h"
#endif
#include "config.example.h"

#ifndef WIFI_BACKUP_SSID
  #define WIFI_BACKUP_SSID ""
#endif
#ifndef WIFI_BACKUP_PASS
  #define WIFI_BACKUP_PASS ""
#endif
#ifndef ECHOBEAN_DEVICE_ID
  #define ECHOBEAN_DEVICE_ID ""
#endif
#ifndef ECHOBEAN_FIRMWARE_VERSION
  #define ECHOBEAN_FIRMWARE_VERSION "1.6.1"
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
constexpr uint32_t kWifiBootRetryIntervalMs = 2000;
constexpr uint32_t kWifiRetryIntervalMs = 10000;
constexpr uint32_t kWifiPortalFallbackMs = 25000;
constexpr uint32_t kPortalAutoRetryMs = 180000;
constexpr uint32_t kMdnsRetryIntervalMs = 5000;
constexpr uint32_t kUploadTimeoutMs = 20000;
constexpr uint8_t kMaxUploadRetries = 3;
constexpr const char* kPrefsNamespace = "echobean_cfg";

struct RuntimeConfig {
  String wifiSsid;
  String wifiPass;
  String wifiSsid1;
  String wifiPass1;
  String wifiSsid2;
  String wifiPass2;
  String serverHost;
  uint16_t serverPort;
  String pairingToken;
  String deviceName;
  String deviceId;
  uint8_t captureMode;
};

RuntimeConfig g_cfg;
String g_activeWifiSsid;
String g_resolvedHost;
uint16_t g_resolvedPort = ECHOBEAN_PORT;
bool g_useTls = false;
bool g_endpointResolved = false;
bool g_mdnsInitialized = false;
uint32_t g_lastMdnsAttemptMs = 0;
uint32_t g_wifiFailSinceMs = 0;
bool g_wifiEverConnected = false;
bool g_portalActive = false;
uint32_t g_portalOpenedMs = 0;
uint32_t g_portalLastActivityMs = 0;
uint32_t g_portalLastLedMs = 0;
WebServer* g_portalServer = nullptr;
DNSServer* g_dnsServer = nullptr;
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

String htmlEscape(const String& raw) {
  String out;
  out.reserve(raw.length());
  for (size_t i = 0; i < raw.length(); ++i) {
    char c = raw[i];
    if (c == '&') out += "&amp;";
    else if (c == '<') out += "&lt;";
    else if (c == '>') out += "&gt;";
    else if (c == '"') out += "&quot;";
    else if (c == '\'') out += "&#39;";
    else out += c;
  }
  return out;
}

bool isPlaceholderDeviceId(const String& rawId) {
  String clean = rawId;
  clean.trim();
  return clean.length() == 0 ||
         clean == "esp32-diy-bean01" ||
         clean == "YOUR_DEVICE_ID";
}

String defaultMacDeviceId() {
  uint64_t mac = ESP.getEfuseMac();
  char buf[24];
  snprintf(
      buf,
      sizeof(buf),
      "esp32-%02x%02x%02x",
      static_cast<unsigned>((mac >> 24) & 0xFF),
      static_cast<unsigned>((mac >> 32) & 0xFF),
      static_cast<unsigned>((mac >> 40) & 0xFF));
  return String(buf);
}

String softApSsid() {
  uint64_t mac = ESP.getEfuseMac();
  char buf[32];
  snprintf(
      buf,
      sizeof(buf),
      "Echooooo-ESP32-%02x%02x",
      static_cast<unsigned>((mac >> 32) & 0xFF),
      static_cast<unsigned>((mac >> 40) & 0xFF));
  return String(buf);
}

bool parseServerEndpointUrl(
    const String& rawHost,
    uint16_t defaultPort,
    String& outHost,
    uint16_t& outPort,
    bool& outUseTls) {
  uint16_t effDefault = (defaultPort > 0) ? defaultPort : 8765;
  outHost = "";
  outPort = effDefault;
  outUseTls = false;

  String s = rawHost;
  s.trim();
  if (s.length() == 0 || s.equalsIgnoreCase("auto")) {
    return false;
  }

  String lower = s;
  lower.toLowerCase();
  bool useTls = false;
  uint16_t port = effDefault;
  int startIdx = 0;

  if (lower.startsWith("https://")) {
    useTls = true;
    port = 443;
    startIdx = 8;
  } else if (lower.startsWith("wss://")) {
    useTls = true;
    port = 443;
    startIdx = 6;
  } else if (lower.startsWith("http://")) {
    useTls = false;
    port = 80;
    startIdx = 7;
  } else if (lower.startsWith("ws://")) {
    useTls = false;
    port = 80;
    startIdx = 5;
  } else if (s.indexOf("://") >= 0) {
    return false;
  }

  String rest = s.substring(startIdx);
  int slashIdx = rest.indexOf('/');
  int queryIdx = rest.indexOf('?');
  int hashIdx = rest.indexOf('#');
  int authEnd = static_cast<int>(rest.length());
  if (slashIdx >= 0 && slashIdx < authEnd) authEnd = slashIdx;
  if (queryIdx >= 0 && queryIdx < authEnd) authEnd = queryIdx;
  if (hashIdx >= 0 && hashIdx < authEnd) authEnd = hashIdx;

  String authority = rest.substring(0, authEnd);
  authority.trim();
  if (authority.length() == 0) {
    return false;
  }

  int colonIdx = authority.lastIndexOf(':');
  if (colonIdx >= 0) {
    String portStr = authority.substring(colonIdx + 1);
    if (portStr.length() == 0) {
      return false;
    }
    for (size_t i = 0; i < portStr.length(); ++i) {
      if (!isdigit(static_cast<unsigned char>(portStr[i]))) {
        return false;
      }
    }
    unsigned long parsed = strtoul(portStr.c_str(), nullptr, 10);
    if (parsed == 0 || parsed > 65535UL) {
      return false;
    }
    port = static_cast<uint16_t>(parsed);
    authority = authority.substring(0, colonIdx);
  }

  if (authority.length() == 0) {
    return false;
  }
  outHost = authority;
  outPort = port;
  outUseTls = useTls;
  return true;
}

String makeServerUrl(const String& path, bool websocket = false) {
  String host = g_resolvedHost;
  uint16_t port = g_resolvedPort;
  bool useTls = g_useTls;

  String lower = host;
  lower.toLowerCase();
  if (lower.startsWith("http://") || lower.startsWith("https://") ||
      lower.startsWith("ws://") || lower.startsWith("wss://")) {
    String parsedHost;
    uint16_t parsedPort = port;
    bool parsedTls = false;
    if (parseServerEndpointUrl(host, g_cfg.serverPort, parsedHost, parsedPort, parsedTls)) {
      host = parsedHost;
      port = parsedPort;
      useTls = parsedTls;
    }
  }

  String effPath = path;
  if (effPath.length() > 0 && !effPath.startsWith("/")) {
    effPath = String("/") + effPath;
  }

  const char* scheme = websocket ? (useTls ? "wss" : "ws") : (useTls ? "https" : "http");
  bool omitPort = (port == 0) || (useTls && port == 443) || (!useTls && port == 80);
  if (omitPort) {
    return String(scheme) + "://" + host + effPath;
  }
  return String(scheme) + "://" + host + ":" + String(port) + effPath;
}

String makeHttpHostHeader() {
  bool omitPort = (g_resolvedPort == 0) ||
                  (g_useTls && g_resolvedPort == 443) ||
                  (!g_useTls && g_resolvedPort == 80);
  if (omitPort) {
    return g_resolvedHost;
  }
  return g_resolvedHost + ":" + String(g_resolvedPort);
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
  return (isValidSsid(g_cfg.wifiSsid1) && g_cfg.wifiSsid1 != g_cfg.wifiSsid) ||
         (isValidSsid(g_cfg.wifiSsid2) && g_cfg.wifiSsid2 != g_cfg.wifiSsid);
}

bool hasWifiCreds() {
  return hasPrimaryWifi() || isValidSsid(g_cfg.wifiSsid1) || isValidSsid(g_cfg.wifiSsid2);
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
  String defDevId = String(ECHOBEAN_DEVICE_ID);
  defDevId.trim();
  if (isPlaceholderDeviceId(defDevId)) {
    defDevId = defaultMacDeviceId();
  }

  g_cfg.wifiSsid = defSsid;
  g_cfg.wifiPass = defPass;
  g_cfg.wifiSsid1 = "";
  g_cfg.wifiPass1 = "";
  g_cfg.wifiSsid2 = defSsid2;
  g_cfg.wifiPass2 = defPass2;
  g_cfg.serverHost = defHost;
  g_cfg.serverPort = defPort;
  g_cfg.pairingToken = String(ECHOBEAN_DEVICE_TOKEN);
  g_cfg.deviceName = defName;
  g_cfg.deviceId = defDevId;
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
    if (prefs.isKey("wifi_ssid1")) {
      String s1 = prefs.getString("wifi_ssid1", "");
      if (s1 != "YOUR_WIFI_SSID") {
        g_cfg.wifiSsid1 = s1;
      }
    }
    if (prefs.isKey("wifi_pass1")) {
      g_cfg.wifiPass1 = prefs.getString("wifi_pass1", "");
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
    if (prefs.isKey("device_id")) {
      String d = prefs.getString("device_id", "");
      d.trim();
      if (!isPlaceholderDeviceId(d)) {
        g_cfg.deviceId = d;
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
  if (parseServerEndpointUrl(g_cfg.serverHost, g_cfg.serverPort, g_resolvedHost, g_resolvedPort, g_useTls)) {
    g_endpointResolved = true;
  } else {
    g_resolvedHost = "";
    g_useTls = false;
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
  String devId = nextCfg.deviceId;
  devId.trim();
  if (isPlaceholderDeviceId(devId)) {
    devId = defaultMacDeviceId();
  }
  uint8_t mode = (nextCfg.captureMode == CAPTURE_MODE_TOGGLE)
                     ? CAPTURE_MODE_TOGGLE
                     : CAPTURE_MODE_VAD;

  prefs.putString("wifi_ssid", nextCfg.wifiSsid);
  prefs.putString("wifi_pass", nextCfg.wifiPass);
  prefs.putString("wifi_ssid1", nextCfg.wifiSsid1);
  prefs.putString("wifi_pass1", nextCfg.wifiPass1);
  prefs.putString("wifi_ssid2", nextCfg.wifiSsid2);
  prefs.putString("wifi_pass2", nextCfg.wifiPass2);
  prefs.putString("server_host", host);
  prefs.putUShort("server_port", port);
  prefs.putString("pairing_token", nextCfg.pairingToken);
  prefs.putString("device_name", name);
  prefs.putString("device_id", devId);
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
                   "\"device_id\":\"" + jsonEscape(g_cfg.deviceId.c_str()) + "\"," +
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

    RuntimeConfig nextCfg = g_cfg;  // preserve backup Wi-Fi, device_id & mode if omitted
    nextCfg.wifiSsid = "";
    nextCfg.wifiPass = "";
    parseJsonString(json, "ssid", nextCfg.wifiSsid);
    parseJsonString(json, "pass", nextCfg.wifiPass);

    // Optional backup Wi-Fi / phone hotspot fields (accept both ssid1/pass1 and ssid2/pass2)
    String backupSsid1;
    if (parseJsonString(json, "ssid1", backupSsid1)) {
      backupSsid1.trim();
      nextCfg.wifiSsid1 = backupSsid1;
    }
    String backupPass1;
    if (parseJsonString(json, "pass1", backupPass1)) {
      nextCfg.wifiPass1 = backupPass1;
    }
    String backupSsid2;
    if (parseJsonString(json, "ssid2", backupSsid2)) {
      backupSsid2.trim();
      nextCfg.wifiSsid2 = backupSsid2;
    }
    String backupPass2;
    if (parseJsonString(json, "pass2", backupPass2)) {
      nextCfg.wifiPass2 = backupPass2;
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

    String parsedDeviceId;
    if (parseJsonString(json, "device_id", parsedDeviceId)) {
      parsedDeviceId.trim();
      if (isPlaceholderDeviceId(parsedDeviceId)) {
        nextCfg.deviceId = defaultMacDeviceId();
      } else {
        nextCfg.deviceId = parsedDeviceId;
      }
    } else if (isPlaceholderDeviceId(nextCfg.deviceId)) {
      nextCfg.deviceId = defaultMacDeviceId();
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
                   jsonEscape(nextCfg.serverHost.c_str()) + "\",\"device_id\":\"" +
                   jsonEscape(nextCfg.deviceId.c_str()) + "\",\"mode\":\"" +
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
  for (size_t i = 0; i < g_cfg.deviceId.length() && mdnsHost.length() < 32; ++i) {
    char c = static_cast<char>(tolower(static_cast<unsigned char>(g_cfg.deviceId[i])));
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

bool isRoutableIpv4(const IPAddress& ip) {
  if (ip[0] == 0 && ip[1] == 0 && ip[2] == 0 && ip[3] == 0) {
    return false;
  }
  if (ip[0] == 127) {
    return false;
  }
  if (ip[0] == 169 && ip[1] == 254) {
    return false;
  }
  return true;
}

bool resolveServerEndpoint(bool force = false) {
  String parsedHost;
  uint16_t parsedPort = g_cfg.serverPort > 0 ? g_cfg.serverPort : 8765;
  bool parsedTls = false;
  if (parseServerEndpointUrl(g_cfg.serverHost, g_cfg.serverPort, parsedHost, parsedPort, parsedTls)) {
    g_resolvedHost = parsedHost;
    g_resolvedPort = parsedPort;
    g_useTls = parsedTls;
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
    IPAddress fallbackIp(0, 0, 0, 0);
    uint16_t fallbackPort = g_cfg.serverPort > 0 ? g_cfg.serverPort : 8765;
    for (int i = 0; i < n; ++i) {
      IPAddress ip = MDNS.IP(i);
      if (ip[0] == 0 && ip[1] == 0 && ip[2] == 0 && ip[3] == 0) {
        String mHost = MDNS.hostname(i);
        mHost.trim();
        if (mHost.endsWith(".local.")) {
          mHost.remove(mHost.length() - 7);
        } else if (mHost.endsWith(".local")) {
          mHost.remove(mHost.length() - 6);
        } else if (mHost.endsWith(".")) {
          mHost.remove(mHost.length() - 1);
        }
        if (mHost.length() > 0) {
          ip = MDNS.queryHost(mHost.c_str(), 1500);
        }
      }
      if (ip[0] == 0 && ip[1] == 0 && ip[2] == 0 && ip[3] == 0) {
        continue;
      }
      uint16_t port = MDNS.port(i);
      uint16_t effPort = (port > 0) ? port : (g_cfg.serverPort > 0 ? g_cfg.serverPort : 8765);
      if (isRoutableIpv4(ip)) {
        g_resolvedHost = ip.toString();
        g_resolvedPort = effPort;
        g_useTls = false;
        g_endpointResolved = true;
        Serial.printf("[mDNS] Discovered Mac backend -> %s:%u\n",
                      g_resolvedHost.c_str(),
                      static_cast<unsigned>(g_resolvedPort));
        return true;
      }
      if (fallbackIp[0] == 0) {
        fallbackIp = ip;
        fallbackPort = effPort;
      }
    }
    if (fallbackIp[0] != 0) {
      g_resolvedHost = fallbackIp.toString();
      g_resolvedPort = fallbackPort;
      g_useTls = false;
      g_endpointResolved = true;
      Serial.printf("[mDNS] Discovered Mac backend (fallback) -> %s:%u\n",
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

void startCaptivePortal(const char* reason);

bool ensureWiFiConnected() {
  pollSerialProvisioning();
  if (g_portalActive) {
    return false;
  }
  if (!hasWifiCreds()) {
    if (!g_loggedMissingWifi) {
      g_loggedMissingWifi = true;
      Serial.println("[WiFi] No Wi-Fi SSID configured yet; launching SoftAP portal & USB pairing...");
    }
    startCaptivePortal("no_wifi_creds");
    return false;
  }
  if (WiFi.status() == WL_CONNECTED) {
    g_wifiFailSinceMs = 0;
    g_wifiEverConnected = true;
    return true;
  }
  uint32_t now = millis();
  if (g_wifiFailSinceMs == 0) {
    g_wifiFailSinceMs = now;
  }
  uint32_t retryInterval = g_wifiEverConnected ? kWifiRetryIntervalMs : kWifiBootRetryIntervalMs;
  if (g_lastWifiAttemptMs != 0 && (now - g_lastWifiAttemptMs) < retryInterval) {
    if ((now - g_wifiFailSinceMs) >= kWifiPortalFallbackMs) {
      startCaptivePortal("wifi_timeout_25s");
    }
    return false;
  }
  g_lastWifiAttemptMs = now;

  const String* candSsids[3] = {&g_cfg.wifiSsid, &g_cfg.wifiSsid1, &g_cfg.wifiSsid2};
  const String* candPasses[3] = {&g_cfg.wifiPass, &g_cfg.wifiPass1, &g_cfg.wifiPass2};
  const char* candLabels[3] = {"primary", "backup1", "backup2"};

  for (size_t i = 0; i < 3; ++i) {
    if (!isValidSsid(*candSsids[i])) {
      continue;
    }
    bool duplicate = false;
    for (size_t j = 0; j < i; ++j) {
      if (isValidSsid(*candSsids[j]) && *candSsids[j] == *candSsids[i]) {
        duplicate = true;
        break;
      }
    }
    if (duplicate) {
      continue;
    }
    if (connectSingleWifi(*candSsids[i], *candPasses[i], candLabels[i])) {
      g_wifiFailSinceMs = 0;
      g_wifiEverConnected = true;
      return true;
    }
  }

  if ((millis() - g_wifiFailSinceMs) >= kWifiPortalFallbackMs) {
    startCaptivePortal("wifi_timeout_25s");
  }
  return false;
}

int postJsonToEndpoint(
    const String& path,
    const String& payload,
    uint32_t timeoutMs,
    String* outResp = nullptr) {
  String url = makeServerUrl(path);
  HTTPClient http;
  http.setTimeout(timeoutMs);

  WiFiClient plainClient;
  WiFiClientSecure* secureClient = nullptr;
  bool began = false;

  if (g_useTls) {
    secureClient = new WiFiClientSecure();
    if (!secureClient) {
      return -1;
    }
    secureClient->setInsecure();
    began = http.begin(*secureClient, url);
  } else {
    began = http.begin(plainClient, url);
  }

  if (!began) {
    delete secureClient;
    return -1;
  }
  http.addHeader("Content-Type", "application/json");
  attachTokenHeader(http);

  int code = http.POST(payload);
  if (outResp) {
    *outResp = http.getString();
  }
  http.end();
  delete secureClient;
  return code;
}

bool registerDevice() {
  if (WiFi.status() != WL_CONNECTED) return false;
  if (!resolveServerEndpoint()) return false;

  String ipStr = WiFi.localIP().toString();
  String payload = String("{") +
      "\"device_id\":\"" + jsonEscape(g_cfg.deviceId.c_str()) + "\"," +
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

  String resp;
  int code = postJsonToEndpoint("/api/devices/register", payload, 5000, &resp);
  if (code < 0) {
    invalidateEndpointIfAuto();
    return false;
  }
  if (code >= 200 && code < 300) {
    g_registered = true;
    g_lastHeartbeatMs = millis();
    Serial.printf("[Device] Registered (%d): %s\n", code, resp.c_str());
    return true;
  }
  Serial.printf("[Device] Register failed (%d): %s\n", code, resp.c_str());
  if (code >= 500) {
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
  String path = String("/api/devices/") + urlEncode(g_cfg.deviceId.c_str()) + "/heartbeat";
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

  int code = postJsonToEndpoint(path, payload, 4000);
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

  WiFiClient plainClient;
  WiFiClientSecure* secureClient = nullptr;
  WiFiClient* client = nullptr;
  if (g_useTls) {
    secureClient = new WiFiClientSecure();
    if (!secureClient) {
      return false;
    }
    secureClient->setInsecure();
    secureClient->setTimeout(kUploadTimeoutMs / 1000);
    client = secureClient;
  } else {
    plainClient.setTimeout(kUploadTimeoutMs / 1000);
    client = &plainClient;
  }

  if (!client->connect(g_resolvedHost.c_str(), g_resolvedPort)) {
    Serial.printf("[Upload] %s connect failed to %s:%u\n",
                  g_useTls ? "TLS" : "TCP",
                  g_resolvedHost.c_str(),
                  static_cast<unsigned>(g_resolvedPort));
    delete secureClient;
    invalidateEndpointIfAuto();
    return false;
  }

  String boundary = String("----EchoBeanESP32_") + String(seq);
  String bodyHead;
  bodyHead.reserve(768);
  bodyHead += appendFormField(boundary, "device_type", "esp32");
  bodyHead += appendFormField(boundary, "device_id", g_cfg.deviceId);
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
      "Host: " + makeHttpHostHeader() + "\r\n" +
      "Connection: close\r\n" +
      "Content-Type: multipart/form-data; boundary=" + boundary + "\r\n" +
      "Content-Length: " + String(totalLen) + "\r\n";
  if (g_cfg.pairingToken.length() > 0) {
    reqHeader += String("X-Device-Token: ") + g_cfg.pairingToken + "\r\n";
  }
  reqHeader += "\r\n";

  setLed(true);
  bool ok =
      writeAll(*client, reinterpret_cast<const uint8_t*>(reqHeader.c_str()), reqHeader.length(), kUploadTimeoutMs) &&
      writeAll(*client, reinterpret_cast<const uint8_t*>(bodyHead.c_str()), bodyHead.length(), kUploadTimeoutMs) &&
      writeAll(*client, reinterpret_cast<const uint8_t*>(pcm), pcmBytes, kUploadTimeoutMs) &&
      writeAll(*client, reinterpret_cast<const uint8_t*>(bodyTail.c_str()), bodyTail.length(), kUploadTimeoutMs);

  if (!ok) {
    setLed(false);
    client->stop();
    delete secureClient;
    Serial.println("[Upload] Failed while streaming multipart body");
    invalidateEndpointIfAuto();
    return false;
  }

  uint32_t waitStart = millis();
  while (!client->available() && client->connected() && (millis() - waitStart) < kUploadTimeoutMs) {
    delay(10);
  }
  String statusLine = client->readStringUntil('\n');
  statusLine.trim();
  while (client->available()) {
    client->read();
  }
  client->stop();
  delete secureClient;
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
  if (!g_chunkBuf || g_chunkCapacitySamples < kFrameSamples) {
    delay(20);
    return;
  }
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
  if (!g_captureActive || !g_chunkBuf || g_chunkCapacitySamples < kFrameSamples) {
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

void handlePortalRoot() {
  if (!g_portalServer) return;
  g_portalLastActivityMs = millis();

  String hostPrefill = isHostAuto() ? String("") : g_cfg.serverHost;
  String backupPrefill = isValidSsid(g_cfg.wifiSsid2) ? g_cfg.wifiSsid2 : g_cfg.wifiSsid1;
  uint16_t port = (g_cfg.serverPort > 0) ? g_cfg.serverPort : 8765;

  String html;
  html.reserve(3200);
  html += F("<!doctype html><html><head><meta charset='utf-8'>"
            "<meta name='viewport' content='width=device-width,initial-scale=1'>"
            "<title>Echooooo ESP32 Setup</title>"
            "<style>"
            "body{margin:0;padding:18px;font-family:-apple-system,system-ui,sans-serif;background:#07090e;color:#f1f5f9;}"
            ".card{max-width:440px;margin:0 auto;background:#121824;border:1px solid #1e293b;border-radius:16px;padding:18px;}"
            "h1{margin:0 0 6px;font-size:20px;color:#fbbf24;}p{margin:0 0 14px;font-size:13px;color:#94a3b8;}"
            "label{display:block;font-size:12px;color:#cbd5e1;margin:10px 0 4px;}"
            "input,select{width:100%;box-sizing:border-box;padding:9px 11px;border-radius:10px;border:1px solid #334155;"
            "background:#07090e;color:#f8fafc;font-size:14px;}"
            ".hint{font-size:11px;color:#64748b;margin-top:4px;}"
            "button{width:100%;margin-top:16px;padding:12px;border:0;border-radius:10px;background:#2dd4bf;"
            "color:#07090e;font-size:15px;font-weight:700;cursor:pointer;}"
            "</style></head><body><div class='card'>"
            "<h1>Echooooo DIY Bean Setup</h1>"
            "<p>Zero-USB wireless provisioning (");
  html += htmlEscape(String(ECHOBEAN_BOARD_NAME));
  html += F("). Enter 2.4GHz Wi-Fi and Mac endpoint.</p>"
            "<form method='POST' action='/save'>"
            "<label>Primary 2.4GHz Wi-Fi SSID *</label>"
            "<input name='ssid' required maxlength='32' value='");
  html += htmlEscape(g_cfg.wifiSsid);
  html += F("' placeholder='HomeWiFi'>"
            "<label>Primary Wi-Fi Password</label>"
            "<input name='pass' type='password' maxlength='64' placeholder='Leave blank if open Wi-Fi'>"
            "<label>Backup Wi-Fi / Hotspot SSID (optional)</label>"
            "<input name='ssid2' maxlength='32' value='");
  html += htmlEscape(backupPrefill);
  html += F("' placeholder='iPhone Hotspot'>"
            "<label>Backup Wi-Fi Password</label>"
            "<input name='pass2' type='password' maxlength='64' placeholder='Optional'>"
            "<label>Mac LAN IP or HTTPS/Tailscale URL (optional)</label>"
            "<input name='host' maxlength='95' value='");
  html += htmlEscape(hostPrefill);
  html += F("' placeholder='auto or https://mac.tailnet.ts.net'>"
            "<div class='hint'>Leave blank for LAN mDNS (_echobean._tcp), or enter LAN IP / Tailscale Funnel https:// URL.</div>"
            "<label>Echooooo Port</label>"
            "<input name='port' type='number' min='1' max='65535' value='");
  html += String(port);
  html += F("'>"
            "<label>Pairing Token (optional)</label>"
            "<input name='token' maxlength='63' value='");
  html += htmlEscape(g_cfg.pairingToken);
  html += F("' placeholder='Matches Mac settings if enabled'>"
            "<label>Device ID (optional)</label>"
            "<input name='device_id' maxlength='47' value='");
  html += htmlEscape(g_cfg.deviceId);
  html += F("' placeholder='esp32-xxxxxx'>"
            "<label>Device Name</label>"
            "<input name='name' maxlength='63' value='");
  html += htmlEscape(g_cfg.deviceName);
  html += F("'>"
            "<label>Capture Mode</label>"
            "<select name='mode'>"
            "<option value='vad'");
  if (g_cfg.captureMode == CAPTURE_MODE_VAD) html += F(" selected");
  html += F(">Hands-Free VAD (auto slice on silence)</option>"
            "<option value='toggle'");
  if (g_cfg.captureMode == CAPTURE_MODE_TOGGLE) html += F(" selected");
  html += F(">Push / Toggle (click to start &amp; stop)</option>"
            "</select>"
            "<button type='submit'>Save &amp; Connect</button>"
            "</form></div></body></html>");

  g_portalServer->sendHeader("Cache-Control", "no-store");
  g_portalServer->send(200, "text/html; charset=utf-8", html);
}

void handlePortalSave() {
  if (!g_portalServer) return;
  g_portalLastActivityMs = millis();

  RuntimeConfig nextCfg = g_cfg;
  nextCfg.wifiSsid = g_portalServer->arg("ssid");
  nextCfg.wifiSsid.trim();
  String submittedPass = g_portalServer->arg("pass");
  if (submittedPass.length() > 0 || nextCfg.wifiSsid != g_cfg.wifiSsid) {
    nextCfg.wifiPass = submittedPass;
  }

  if (g_portalServer->hasArg("ssid1")) {
    nextCfg.wifiSsid1 = g_portalServer->arg("ssid1");
    nextCfg.wifiSsid1.trim();
  }
  if (g_portalServer->hasArg("pass1")) {
    String p1 = g_portalServer->arg("pass1");
    if (p1.length() > 0 || nextCfg.wifiSsid1 != g_cfg.wifiSsid1) {
      nextCfg.wifiPass1 = p1;
    }
  }
  if (g_portalServer->hasArg("ssid2")) {
    String prevSsid2 = g_cfg.wifiSsid2;
    String prevSsid1 = g_cfg.wifiSsid1;
    nextCfg.wifiSsid2 = g_portalServer->arg("ssid2");
    nextCfg.wifiSsid2.trim();
    if (g_portalServer->hasArg("pass2")) {
      String p2 = g_portalServer->arg("pass2");
      if (p2.length() > 0) {
        nextCfg.wifiPass2 = p2;
      } else if (nextCfg.wifiSsid2.length() == 0) {
        nextCfg.wifiPass2 = "";
      } else if (nextCfg.wifiSsid2 == prevSsid2) {
        nextCfg.wifiPass2 = g_cfg.wifiPass2;
      } else if (prevSsid2.length() == 0 && nextCfg.wifiSsid2 == prevSsid1) {
        nextCfg.wifiPass2 = g_cfg.wifiPass1;
        nextCfg.wifiSsid1 = "";
        nextCfg.wifiPass1 = "";
      } else {
        nextCfg.wifiPass2 = "";
      }
    }
  }

  nextCfg.serverHost = g_portalServer->arg("host");
  nextCfg.serverHost.trim();
  if (nextCfg.serverHost.length() == 0) {
    nextCfg.serverHost = "auto";
  }

  long parsedPort = g_portalServer->arg("port").toInt();
  nextCfg.serverPort = (parsedPort > 0 && parsedPort <= 65535L)
                           ? static_cast<uint16_t>(parsedPort)
                           : 8765;

  if (g_portalServer->hasArg("token")) {
    nextCfg.pairingToken = g_portalServer->arg("token");
    nextCfg.pairingToken.trim();
  }

  if (g_portalServer->hasArg("device_id")) {
    String rawId = g_portalServer->arg("device_id");
    rawId.trim();
    nextCfg.deviceId = isPlaceholderDeviceId(rawId) ? defaultMacDeviceId() : rawId;
  } else if (isPlaceholderDeviceId(nextCfg.deviceId)) {
    nextCfg.deviceId = defaultMacDeviceId();
  }

  if (g_portalServer->hasArg("name")) {
    String rawName = g_portalServer->arg("name");
    rawName.trim();
    if (rawName.length() > 0) {
      nextCfg.deviceName = rawName;
    }
  }
  if (nextCfg.deviceName.length() == 0) {
    nextCfg.deviceName = String(ECHOBEAN_DEVICE_NAME);
  }

  if (g_portalServer->hasArg("mode")) {
    String rawMode = g_portalServer->arg("mode");
    rawMode.trim();
    if (rawMode.equalsIgnoreCase("toggle") || rawMode == "1") {
      nextCfg.captureMode = CAPTURE_MODE_TOGGLE;
    } else if (rawMode.equalsIgnoreCase("vad") || rawMode == "0") {
      nextCfg.captureMode = CAPTURE_MODE_VAD;
    }
  }

  if (!isValidSsid(nextCfg.wifiSsid)) {
    g_portalServer->send(
        400,
        "text/html; charset=utf-8",
        "<!doctype html><html><body style='font-family:sans-serif;background:#07090e;color:#fecaca;padding:24px'>"
        "<h2>Wi-Fi SSID is required</h2><p><a href='/' style='color:#2dd4bf'>Go back</a></p></body></html>");
    return;
  }

  if (!saveRuntimeConfig(nextCfg)) {
    g_portalServer->send(500, "text/plain", "Failed to save NVS config");
    return;
  }

  g_cfg = nextCfg;
  const char* savedHtml =
      "<!doctype html><html><head><meta charset='utf-8'>"
      "<meta name='viewport' content='width=device-width,initial-scale=1'>"
      "<title>Saved</title><style>"
      "body{margin:0;padding:24px;font-family:-apple-system,system-ui,sans-serif;background:#07090e;color:#f1f5f9;}"
      ".card{max-width:420px;margin:0 auto;background:#121824;border:1px solid #1e293b;border-radius:16px;padding:20px;}"
      "</style></head><body><div class='card'>"
      "<h2>Configuration Saved</h2>"
      "<p>Echooooo DIY Bean is restarting to join your Wi-Fi and connect to Mac.</p>"
      "</div></body></html>";
  g_portalServer->send(200, "text/html; charset=utf-8", savedHtml);

  uint32_t waitStart = millis();
  while ((millis() - waitStart) < 1000) {
    if (g_portalServer) {
      g_portalServer->handleClient();
    }
    delay(10);
  }
  ESP.restart();
}

void handleCaptiveRedirect() {
  if (!g_portalServer) return;
  g_portalLastActivityMs = millis();
  g_portalServer->sendHeader("Location", "http://192.168.4.1/", true);
  g_portalServer->send(302, "text/plain", "");
}

void stopCaptivePortal() {
  if (!g_portalActive) return;
  Serial.println("[Portal] Stopping SoftAP captive portal -> returning to Wi-Fi STA...");
  if (g_portalServer) {
    g_portalServer->stop();
    delete g_portalServer;
    g_portalServer = nullptr;
  }
  if (g_dnsServer) {
    g_dnsServer->stop();
    delete g_dnsServer;
    g_dnsServer = nullptr;
  }
  WiFi.softAPdisconnect(true);
  WiFi.mode(WIFI_STA);
  setLed(false);
  g_portalActive = false;

  if (!g_chunkBuf) {
    (void)allocateChunkBuffer();
  }
}

void startCaptivePortal(const char* reason) {
  if (g_portalActive) return;

  // Release large DRAM capture chunk buffer before bringing up SoftAP + HTTP/DNS servers
  if (!psramFound() && g_chunkBuf != nullptr) {
    free(g_chunkBuf);
    g_chunkBuf = nullptr;
    g_chunkCapacitySamples = 0;
  }

  g_captureActive = false;
  g_collectedSamples = 0;
  g_voicedFrames = 0;
  g_trailingSilenceMs = 0;
  resetPreRoll();

  String apName = softApSsid();
  IPAddress apIp(192, 168, 4, 1);
  IPAddress netMask(255, 255, 255, 0);

  WiFi.disconnect(false, false);
  WiFi.mode(WIFI_AP);
  delay(100);
  WiFi.softAPConfig(apIp, apIp, netMask);
  WiFi.softAP(apName.c_str());

  g_dnsServer = new DNSServer();
  if (g_dnsServer) {
    g_dnsServer->start(53, "*", apIp);
  }

  g_portalServer = new WebServer(80);
  if (g_portalServer) {
    g_portalServer->on("/", HTTP_GET, handlePortalRoot);
    g_portalServer->on("/save", HTTP_POST, handlePortalSave);
    g_portalServer->on("/generate_204", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->on("/gen_204", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->on("/hotspot-detect.html", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->on("/library/test/success.html", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->on("/connecttest.txt", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->on("/ncsi.txt", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->on("/success.txt", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->on("/canonical.html", HTTP_GET, handleCaptiveRedirect);
    g_portalServer->onNotFound(handleCaptiveRedirect);
    g_portalServer->begin();
  }

  g_portalActive = true;
  g_portalOpenedMs = millis();
  g_portalLastActivityMs = g_portalOpenedMs;
  g_portalLastLedMs = g_portalOpenedMs;

  Serial.printf("[Portal] SoftAP ready (%s): SSID=%s URL=http://192.168.4.1 (USB serial also active)\n",
                reason ? reason : "setup",
                apName.c_str());
}

void stepCaptivePortal() {
  if (g_dnsServer) {
    g_dnsServer->processNextRequest();
  }
  if (g_portalServer) {
    g_portalServer->handleClient();
  }
  pollSerialProvisioning();

  uint32_t now = millis();
  if (WiFi.softAPgetStationNum() > 0) {
    g_portalLastActivityMs = now;
  }

  // Heartbeat LED pattern while waiting in SoftAP portal mode
  if ((now - g_portalLastLedMs) >= 1200) {
    g_portalLastLedMs = now;
    blinkLed(2, 45, 70);
  }

  if (hasWifiCreds() &&
      WiFi.softAPgetStationNum() == 0 &&
      (now - g_portalLastActivityMs) >= kPortalAutoRetryMs) {
    stopCaptivePortal();
    g_wifiFailSinceMs = millis();
    g_lastWifiAttemptMs = 0;
  } else {
    delay(5);
  }
}

}  // namespace

void setup() {
  Serial.begin(115200);
  delay(300);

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
  Serial.printf("\n[Echooooo] Booting %s (fw=%s, device_id=%s)\n",
                ECHOBEAN_BOARD_NAME,
                ECHOBEAN_FIRMWARE_VERSION,
                g_cfg.deviceId.c_str());
  pollSerialProvisioning();

  g_sessionId = makeSessionId();
  Serial.printf("[Echooooo] Session=%s host=%s:%u tls=%s mode=%s backup_wifi=%s\n",
                g_sessionId.c_str(),
                g_cfg.serverHost.c_str(),
                static_cast<unsigned>(g_cfg.serverPort),
                g_useTls ? "yes" : "no",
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

  if (!hasWifiCreds()) {
    startCaptivePortal("no_wifi_creds");
  } else if (ensureWiFiConnected()) {
    registerDevice();
  }
  blinkLed(2, 80, 80);
}

void loop() {
  pollSerialProvisioning();
  if (g_portalActive) {
    stepCaptivePortal();
    return;
  }

  handleButtonEvent(pollButtonEvent());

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
