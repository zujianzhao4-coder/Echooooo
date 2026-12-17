#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * 5MB Internal Flash Offline Recording Ring/Slot Store (0-PSRAM safe)
 *
 * Partition: "offline_rec" (data, subtype 0x80, 0x2B0000..0x7FFFFF = 5.31 MB)
 * Geometry : 16 fixed slots x 320 KB (0x50000 = 80 x 4KB flash sectors) = 5.00 MB
 * Payload  : 327,616 B / slot (~40.9s of 4:1 IMA-ADPCM @ 16kHz mono, 8 KB/s)
 * Total    : ~10.9 minutes of power-loss-safe, CRC32-verified offline audio
 * RAM cost : < 1 KB (<= 512 B metadata + 512 B stack scan scratch)
 */

#define ECHOBEAN_OFFLINE_PARTITION_LABEL   "offline_rec"
#define ECHOBEAN_OFFLINE_PARTITION_SUBTYPE 0x80
#define ECHOBEAN_OFFLINE_MAGIC             0xEB0FF14EU
#define ECHOBEAN_OFFLINE_VERSION           1U
#define ECHOBEAN_OFFLINE_HEADER_SIZE       64U
#define ECHOBEAN_OFFLINE_SECTOR_SIZE       4096U
#define ECHOBEAN_OFFLINE_MAX_SLOTS         16U
#define ECHOBEAN_OFFLINE_DEFAULT_SLOT_SIZE (320U * 1024U)
#define ECHOBEAN_OFFLINE_SAMPLE_RATE       16000U

#define ECHOBEAN_OFFLINE_OK                0
#define ECHOBEAN_OFFLINE_ERR_INVALID       (-1)
#define ECHOBEAN_OFFLINE_ERR_SLOT_FULL     (-2)
#define ECHOBEAN_OFFLINE_ERR_IO            (-3)
#define ECHOBEAN_OFFLINE_ERR_EMPTY         (-4)

typedef struct {
    uint32_t slot_index;
    uint32_t seq;
    uint32_t sample_rate;
    uint32_t data_len;
    uint32_t crc32;
    bool is_highlight;
} echobean_offline_slot_info_t;

/* Core lifecycle & ring-slot API */
int echobean_offline_init(void);
size_t echobean_offline_pending_count(void);
int echobean_offline_begin_slot(bool is_highlight);
int echobean_offline_append_adpcm(const uint8_t *data, size_t len);
void echobean_offline_mark_highlight(void);
int echobean_offline_commit_slot(void);
void echobean_offline_abort_slot(void);
int echobean_offline_peek_oldest(echobean_offline_slot_info_t *out_info);
int echobean_offline_read_chunk(
    uint32_t slot_index,
    size_t offset,
    uint8_t *out_buf,
    size_t len);
int echobean_offline_pop_oldest(void);
int echobean_offline_pop_if_seq(uint32_t expected_seq);

/* Introspection & coordination helpers */
bool echobean_offline_is_recording(void);
size_t echobean_offline_active_bytes(void);
size_t echobean_offline_slot_capacity_bytes(void);
void echobean_offline_touch_usb_sync(void);
bool echobean_offline_is_usb_sync_busy(uint32_t quiet_ms);

#ifndef ESP_PLATFORM
/* Host unit-test backing-memory injection (emulates NOR flash 0xFF erase & bit-AND writes) */
int echobean_offline_host_set_storage(
    uint8_t *backing_buf,
    size_t backing_size,
    size_t slot_size,
    size_t slot_count,
    bool erase_now);
#endif

#ifdef __cplusplus
}
#endif
