# Echooooo ESP32 & 外部硬件录音板接入协议（V1）

Echooooo 后端已内置统一音频采集入口，兼容 **Wi-Fi HTTP 直传**（`POST /api/ingest/audio`）与 **WebSocket 流式分片**（`WS /ws/ingest/esp32`），复用同一套 `ffmpeg` 归一化、静音拦截、高精度 ASR 转录与知识库沉淀流水线。

---

## 1. HTTP 分片上传：`POST /api/ingest/audio`

### 鉴权 Header（可选，当 Mac 端设置了 `pairing_token` 时启用）
- `X-Device-Token: <pairing_token>`（或 `X-EchoBean-Token` / `Authorization: Bearer <pairing_token>`）

### `multipart/form-data` 字段定义

| 字段名 | 必填 | 默认值 | 说明 |
|---|---|---|---|
| `file` | 是 | - | 音频二进制负载 |
| `device_type` | 否 | `esp32` | `ios` \| `esp32` \| `mac` \| `custom` |
| `device_id` | 否 | `""` | 硬件唯一标识，如 `esp32-s3-desk01` |
| `session_id` | 否 | `""` | 本次录音会话 ID |
| `seq` | 否 | `""` | 单调递增分片序号；与 `session_id` 组合自动实现断点重试幂等 |
| `chunk_id` | 否 | 自动生成 | 显式幂等键；若省略且传 `session_id`+`seq`，后端自动合成 |
| `codec` | 否 | `m4a` | `pcm16`（raw s16le）\| `wav` \| `opus` \| `m4a` |
| `sample_rate` | 否 | `16000` | 采样率（`8000`–`48000`） |
| `channels` | 否 | `1` | 声道数（`1` 或 `2`） |
| `recorded_at` | 否 | 当前时间 | ISO-8601 时间戳（推荐含本地时区偏移） |
| `is_highlight` | 否 | `false` | 硬件物理按键打标（`true` / `false`） |
| `highlight_note` | 否 | `""` | 高光备注 |
| `sync` | Query | `0` | `?sync=1` 同步等待转录结果；默认 `0` 入队秒回 |

> 说明：当 `codec=pcm16` 或 `codec=opus` 时，后端自动调用 `ffmpeg` 封装为标准 16kHz 单声道 WAV，同时支持 Mac / iOS 端直接回放原声。

### Arduino / ESP-IDF (`HTTPClient`) 最小上传示例

```cpp
#include <WiFi.h>
#include <HTTPClient.h>

// 假设已从 I2S DMA 采集到 16kHz 16-bit mono PCM 缓冲 pcmBuf (长度 pcmBytes)
bool uploadPcm16Chunk(const String& hostIp, uint16_t port,
                      const String& deviceId, const String& sessionId, uint32_t seq,
                      const uint8_t* pcmBuf, size_t pcmBytes, const String& token = "") {
  HTTPClient http;
  String url = "http://" + hostIp + ":" + String(port) + "/api/ingest/audio";
  http.begin(url);

  String boundary = "----EchoBeanESP32Boundary";
  http.addHeader("Content-Type", "multipart/form-data; boundary=" + boundary);
  if (token.length() > 0) {
    http.addHeader("X-Device-Token", token);
  }

  String head =
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"device_type\"\r\n\r\nesp32\r\n"
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"device_id\"\r\n\r\n" + deviceId + "\r\n"
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"session_id\"\r\n\r\n" + sessionId + "\r\n"
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"seq\"\r\n\r\n" + String(seq) + "\r\n"
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"codec\"\r\n\r\npcm16\r\n"
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"sample_rate\"\r\n\r\n16000\r\n"
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"channels\"\r\n\r\n1\r\n"
      "--" + boundary + "\r\n"
      "Content-Disposition: form-data; name=\"file\"; filename=\"chunk.pcm\"\r\n"
      "Content-Type: application/octet-stream\r\n\r\n";
  String tail = "\r\n--" + boundary + "--\r\n";

  size_t totalLen = head.length() + pcmBytes + tail.length();
  uint8_t* body = (uint8_t*)malloc(totalLen);
  if (!body) { http.end(); return false; }
  memcpy(body, head.c_str(), head.length());
  memcpy(body + head.length(), pcmBuf, pcmBytes);
  memcpy(body + head.length() + pcmBytes, tail.c_str(), tail.length());

  int code = http.POST(body, totalLen);
  free(body);
  http.end();
  return code == 200;
}
```

---

## 2. WebSocket 流式接入：`WS /ws/ingest/esp32`

适合 ESP32 持续推流（低延迟实时切片）：
1. 连接 `ws://<Mac_LAN_IP>:8765/ws/ingest/esp32`（如需鉴权携带 Header `X-Device-Token` 或 Query `?token=...`）。
2. 发送控制帧声明会话参数：
   ```json
   {
     "type": "start",
     "device_type": "esp32",
     "device_id": "esp32-s3-collar",
     "session_id": "20261214-01",
     "codec": "pcm16",
     "sample_rate": 16000,
     "channels": 1,
     "chunk_sec": 15,
     "sync": true
   }
   ```
3. 持续发送二进制音频帧（Binary frame）；服务端按 `chunk_sec` 自动切片落盘转录，或由客户端发 `{"type":"flush"}` / `{"type":"stop"}` 主动提交当前缓冲，并返回确认 JSON：
   ```json
   {
     "ok": true,
     "event": "chunk_committed",
     "task_id": "audio_...",
     "seq": 1,
     "status": "done",
     "transcript": "..."
   }
   ```

---

## 3. Omi 类 BLE 穿戴设备经 iPhone 中继架构

无 Wi-Fi 场景（例如佩戴式 ESP32-S3 + INMP441 麦克风）：
1. **ESP32-S3 BLE GATT Notify**：将 Opus / PCM16 帧通过 BLE Notify 推给 iPhone 端 Echooooo App（低功耗蓝牙连接比全天候 Wi-Fi 更省电）。
2. **iPhone 中继入队**：iPhone 收到后按 15~300 秒攒成切片进入本地 `SyncQueueStore`（离线持久化，零数据丢失）。
3. **局域网回流 Mac**：回到 Wi-Fi 环境后经 Bonjour（`_echobean._tcp`）调用 `POST /api/ingest/audio`（带 `device_type=esp32`、`session_id`、`seq`）自动沉淀到 Obsidian / 云盘 / NotebookLM。
