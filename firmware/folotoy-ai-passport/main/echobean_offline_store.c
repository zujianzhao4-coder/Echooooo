#include "echobean_offline_store.h"

#include <string.h>

#ifdef ESP_PLATFORM
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"

#include "esp_err.h"
#include "esp_log.h"
#include "esp_partition.h"
#include "esp_timer.h"
#include "nvs.h"
#endif

#define OFFLINE_NVS_NAMESPACE "echobean_cfg"
#define OFFLINE_NVS_KEY_SEQ   "offline_seq"

/* ============================================================================
 * 64-byte Flash Slot Header (written atomically on commit after payload)
 * ============================================================================ */

#define OFFLINE_FLAG_HIGHLIGHT (1U << 0)

typedef struct {
    uint32_t magic;        /* 0xEB0FF14E */
    uint16_t version;      /* ECHOBEAN_OFFLINE_VERSION (1) */
    uint16_t flags;        /* bit0: is_highlight */
    uint32_t seq;          /* monotonically increasing sequence >= 1 */
    uint32_t sample_rate;  /* 16000 */
    uint32_t data_len;     /* ADPCM payload byte length */
    uint32_t crc32;        /* IEEE 802.3 CRC32 over payload bytes */
    uint32_t header_crc32; /* IEEE 802.3 CRC32 over bytes [0..23] */
    uint8_t reserved[36];  /* 0xFF-padded to 64 bytes */
} offline_slot_header_t;

_Static_assert(sizeof(offline_slot_header_t) == ECHOBEAN_OFFLINE_HEADER_SIZE,
               "offline_slot_header_t must be 64 bytes");

typedef struct {
    bool valid;
    bool is_highlight;
    uint32_t seq;
    uint32_t sample_rate;
    uint32_t data_len;
    uint32_t crc32;
} slot_meta_t;

typedef struct {
    bool initialized;
    size_t slot_size;
    size_t slot_count;
    size_t total_size;

    slot_meta_t slots[ECHOBEAN_OFFLINE_MAX_SLOTS];
    uint32_t next_seq;

    /* Active write cursor */
    bool active;
    uint32_t active_slot;
    uint32_t active_seq;
    size_t active_len;
    size_t active_erased_until;
    uint32_t active_crc;
    bool active_highlight;

#ifdef ESP_PLATFORM
    const esp_partition_t *part;
#else
    uint8_t *host_buf;
    size_t host_buf_size;
    uint32_t host_persisted_next_seq;
#endif
} offline_store_ctx_t;

static offline_store_ctx_t s_store;

#ifdef ESP_PLATFORM
static const char *TAG = "echobean_offline";
static SemaphoreHandle_t s_store_lock;
static volatile int64_t s_usb_sync_last_us;

static void offline_lock(void)
{
    if (!s_store_lock) {
        s_store_lock = xSemaphoreCreateRecursiveMutex();
    }
    if (s_store_lock) {
        (void)xSemaphoreTakeRecursive(s_store_lock, portMAX_DELAY);
    }
}

static void offline_unlock(void)
{
    if (s_store_lock) {
        (void)xSemaphoreGiveRecursive(s_store_lock);
    }
}

static uint32_t load_persisted_min_next_seq(void)
{
    nvs_handle_t nvs = 0;
    if (nvs_open(OFFLINE_NVS_NAMESPACE, NVS_READONLY, &nvs) != ESP_OK) {
        return 1U;
    }
    uint32_t seq = 1U;
    if (nvs_get_u32(nvs, OFFLINE_NVS_KEY_SEQ, &seq) != ESP_OK || seq == 0U) {
        seq = 1U;
    }
    nvs_close(nvs);
    return seq;
}

static void persist_min_next_seq(uint32_t candidate_next)
{
    if (candidate_next == 0U) {
        candidate_next = 1U;
    }
    nvs_handle_t nvs = 0;
    if (nvs_open(OFFLINE_NVS_NAMESPACE, NVS_READWRITE, &nvs) != ESP_OK) {
        return;
    }
    uint32_t cur = 0U;
    if (nvs_get_u32(nvs, OFFLINE_NVS_KEY_SEQ, &cur) != ESP_OK || cur < candidate_next) {
        if (nvs_set_u32(nvs, OFFLINE_NVS_KEY_SEQ, candidate_next) == ESP_OK) {
            (void)nvs_commit(nvs);
        }
    }
    nvs_close(nvs);
}
#else
static void offline_lock(void) {}
static void offline_unlock(void) {}

static uint32_t load_persisted_min_next_seq(void)
{
    return (s_store.host_persisted_next_seq > 0U) ? s_store.host_persisted_next_seq : 1U;
}

static void persist_min_next_seq(uint32_t candidate_next)
{
    if (candidate_next > s_store.host_persisted_next_seq) {
        s_store.host_persisted_next_seq = candidate_next;
    }
}
#endif

/* ============================================================================
 * Compact IEEE 802.3 CRC32 (zero lookup table -> saves 1 KB flash/RAM)
 * ============================================================================ */

static uint32_t crc32_update(uint32_t crc, const uint8_t *data, size_t len)
{
    for (size_t i = 0; i < len; ++i) {
        crc ^= (uint32_t)data[i];
        for (int bit = 0; bit < 8; ++bit) {
            uint32_t mask = (uint32_t)(-(int32_t)(crc & 1U));
            crc = (crc >> 1) ^ (0xEDB88320U & mask);
        }
    }
    return crc;
}

static uint32_t crc32_calc(const uint8_t *data, size_t len)
{
    return crc32_update(0xFFFFFFFFU, data, len) ^ 0xFFFFFFFFU;
}

/* ============================================================================
 * Flash Backing Abstraction (ESP-IDF esp_partition vs Host NOR emulation)
 * ============================================================================ */

static int flash_read(size_t offset, void *dst, size_t len)
{
    if (!dst || len == 0) {
        return ECHOBEAN_OFFLINE_OK;
    }
    if (offset > s_store.total_size || len > s_store.total_size - offset) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
#ifdef ESP_PLATFORM
    if (!s_store.part) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
    return (esp_partition_read(s_store.part, offset, dst, len) == ESP_OK)
        ? ECHOBEAN_OFFLINE_OK
        : ECHOBEAN_OFFLINE_ERR_IO;
#else
    if (!s_store.host_buf) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
    memcpy(dst, s_store.host_buf + offset, len);
    return ECHOBEAN_OFFLINE_OK;
#endif
}

static int flash_write(size_t offset, const void *src, size_t len)
{
    if (!src || len == 0) {
        return ECHOBEAN_OFFLINE_OK;
    }
    if (offset > s_store.total_size || len > s_store.total_size - offset) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
#ifdef ESP_PLATFORM
    if (!s_store.part) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
    return (esp_partition_write(s_store.part, offset, src, len) == ESP_OK)
        ? ECHOBEAN_OFFLINE_OK
        : ECHOBEAN_OFFLINE_ERR_IO;
#else
    if (!s_store.host_buf) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
    /* Emulate NOR flash physics: writes can only transition bits 1 -> 0 */
    const uint8_t *in = (const uint8_t *)src;
    for (size_t i = 0; i < len; ++i) {
        s_store.host_buf[offset + i] &= in[i];
    }
    return ECHOBEAN_OFFLINE_OK;
#endif
}

static int flash_erase_sector(size_t offset)
{
    if ((offset % ECHOBEAN_OFFLINE_SECTOR_SIZE) != 0 ||
        offset + ECHOBEAN_OFFLINE_SECTOR_SIZE > s_store.total_size) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
#ifdef ESP_PLATFORM
    if (!s_store.part) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
    return (esp_partition_erase_range(s_store.part, offset, ECHOBEAN_OFFLINE_SECTOR_SIZE) == ESP_OK)
        ? ECHOBEAN_OFFLINE_OK
        : ECHOBEAN_OFFLINE_ERR_IO;
#else
    if (!s_store.host_buf) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
    memset(s_store.host_buf + offset, 0xFF, ECHOBEAN_OFFLINE_SECTOR_SIZE);
    return ECHOBEAN_OFFLINE_OK;
#endif
}

/* ============================================================================
 * Slot Validation & Index Selection
 * ============================================================================ */

static bool verify_slot_on_flash(uint32_t idx, slot_meta_t *out_meta)
{
    if (!out_meta || idx >= s_store.slot_count) {
        return false;
    }
    memset(out_meta, 0, sizeof(*out_meta));

    size_t slot_base = (size_t)idx * s_store.slot_size;
    offline_slot_header_t hdr;
    if (flash_read(slot_base, &hdr, sizeof(hdr)) != ECHOBEAN_OFFLINE_OK) {
        return false;
    }

    if (hdr.magic != ECHOBEAN_OFFLINE_MAGIC || hdr.version != ECHOBEAN_OFFLINE_VERSION) {
        return false;
    }

    uint32_t expected_hdr_crc = crc32_calc((const uint8_t *)&hdr, 24U);
    if (hdr.header_crc32 != expected_hdr_crc) {
        return false;
    }

    size_t max_payload = s_store.slot_size - ECHOBEAN_OFFLINE_HEADER_SIZE;
    if (hdr.seq == 0 || hdr.data_len == 0 || hdr.data_len > max_payload ||
        hdr.sample_rate < 8000U || hdr.sample_rate > 48000U) {
        return false;
    }

    /* Stream-verify payload CRC32 using a tiny 512 B stack scratch buffer (0-PSRAM safe) */
    uint8_t scratch[512];
    uint32_t running_crc = 0xFFFFFFFFU;
    size_t remaining = hdr.data_len;
    size_t pos = slot_base + ECHOBEAN_OFFLINE_HEADER_SIZE;
    while (remaining > 0) {
        size_t chunk = (remaining > sizeof(scratch)) ? sizeof(scratch) : remaining;
        if (flash_read(pos, scratch, chunk) != ECHOBEAN_OFFLINE_OK) {
            return false;
        }
        running_crc = crc32_update(running_crc, scratch, chunk);
        pos += chunk;
        remaining -= chunk;
    }
    if ((running_crc ^ 0xFFFFFFFFU) != hdr.crc32) {
        return false;
    }

    out_meta->valid = true;
    out_meta->is_highlight = ((hdr.flags & OFFLINE_FLAG_HIGHLIGHT) != 0);
    out_meta->seq = hdr.seq;
    out_meta->sample_rate = hdr.sample_rate;
    out_meta->data_len = hdr.data_len;
    out_meta->crc32 = hdr.crc32;
    return true;
}

static int find_oldest_valid_slot(void)
{
    int best_idx = -1;
    uint32_t best_seq = 0;
    for (size_t i = 0; i < s_store.slot_count; ++i) {
        if (!s_store.slots[i].valid) {
            continue;
        }
        if (best_idx < 0 || s_store.slots[i].seq < best_seq) {
            best_idx = (int)i;
            best_seq = s_store.slots[i].seq;
        }
    }
    return best_idx;
}

static int pick_write_slot(void)
{
    /* Prefer first free slot */
    for (size_t i = 0; i < s_store.slot_count; ++i) {
        if (!s_store.slots[i].valid) {
            return (int)i;
        }
    }
    /* Ring-buffer wrap-around: overwrite oldest committed slot when full */
    return find_oldest_valid_slot();
}

/* ============================================================================
 * Public API
 * ============================================================================ */

#ifndef ESP_PLATFORM
int echobean_offline_host_set_storage(
    uint8_t *backing_buf,
    size_t backing_size,
    size_t slot_size,
    size_t slot_count,
    bool erase_now)
{
    if (!backing_buf || slot_count == 0 || slot_count > ECHOBEAN_OFFLINE_MAX_SLOTS ||
        slot_size < ECHOBEAN_OFFLINE_SECTOR_SIZE ||
        (slot_size % ECHOBEAN_OFFLINE_SECTOR_SIZE) != 0 ||
        backing_size < slot_size * slot_count) {
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    memset(&s_store, 0, sizeof(s_store));
    s_store.host_buf = backing_buf;
    s_store.host_buf_size = backing_size;
    s_store.slot_size = slot_size;
    s_store.slot_count = slot_count;
    s_store.total_size = slot_size * slot_count;
    if (erase_now) {
        memset(backing_buf, 0xFF, s_store.total_size);
        s_store.host_persisted_next_seq = 1U;
    } else if (s_store.host_persisted_next_seq == 0U) {
        s_store.host_persisted_next_seq = 1U;
    }
    return ECHOBEAN_OFFLINE_OK;
}
#endif

int echobean_offline_init(void)
{
#ifdef ESP_PLATFORM
    memset(&s_store, 0, sizeof(s_store));
    const esp_partition_t *part = esp_partition_find_first(
        ESP_PARTITION_TYPE_DATA,
        (esp_partition_subtype_t)ECHOBEAN_OFFLINE_PARTITION_SUBTYPE,
        ECHOBEAN_OFFLINE_PARTITION_LABEL);
    if (!part) {
        part = esp_partition_find_first(
            ESP_PARTITION_TYPE_DATA,
            ESP_PARTITION_SUBTYPE_ANY,
            ECHOBEAN_OFFLINE_PARTITION_LABEL);
    }
    if (!part || part->size < ECHOBEAN_OFFLINE_DEFAULT_SLOT_SIZE) {
        ESP_LOGW(TAG, "Partition '%s' not found or too small; offline cache disabled",
                 ECHOBEAN_OFFLINE_PARTITION_LABEL);
        return ECHOBEAN_OFFLINE_ERR_IO;
    }

    s_store.part = part;
    s_store.slot_size = ECHOBEAN_OFFLINE_DEFAULT_SLOT_SIZE;
    size_t max_slots = part->size / s_store.slot_size;
    if (max_slots > ECHOBEAN_OFFLINE_MAX_SLOTS) {
        max_slots = ECHOBEAN_OFFLINE_MAX_SLOTS;
    }
    s_store.slot_count = max_slots;
    s_store.total_size = part->size;
#else
    if (!s_store.host_buf || s_store.slot_count == 0 || s_store.slot_size == 0) {
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    /* Preserve host backing buffer geometry, clear runtime cache before rescan */
    memset(s_store.slots, 0, sizeof(s_store.slots));
    s_store.active = false;
    s_store.active_slot = 0;
    s_store.active_seq = 0;
    s_store.active_len = 0;
    s_store.active_erased_until = 0;
    s_store.active_crc = 0;
    s_store.active_highlight = false;
#endif

    uint32_t max_seq = 0;
    size_t valid_count = 0;
    for (uint32_t i = 0; i < (uint32_t)s_store.slot_count; ++i) {
        if (verify_slot_on_flash(i, &s_store.slots[i])) {
            valid_count++;
            if (s_store.slots[i].seq > max_seq) {
                max_seq = s_store.slots[i].seq;
            }
        }
    }
    uint32_t flash_next = (max_seq < UINT32_MAX) ? (max_seq + 1U) : 1U;
    uint32_t persisted_next = load_persisted_min_next_seq();
    s_store.next_seq = (persisted_next > flash_next) ? persisted_next : flash_next;
    if (s_store.next_seq == 0U) {
        s_store.next_seq = 1U;
    }
    s_store.initialized = true;

#ifdef ESP_PLATFORM
    ESP_LOGI(
        TAG,
        "Offline flash cache ready: %u slots x %u KB (%u pending, next_seq=%lu)",
        (unsigned)s_store.slot_count,
        (unsigned)(s_store.slot_size / 1024U),
        (unsigned)valid_count,
        (unsigned long)s_store.next_seq);
#else
    (void)valid_count;
#endif
    return ECHOBEAN_OFFLINE_OK;
}

size_t echobean_offline_pending_count(void)
{
    offline_lock();
    size_t count = 0;
    if (s_store.initialized) {
        for (size_t i = 0; i < s_store.slot_count; ++i) {
            if (s_store.slots[i].valid) {
                count++;
            }
        }
    }
    offline_unlock();
    return count;
}

int echobean_offline_begin_slot(bool is_highlight)
{
    offline_lock();
    if (!s_store.initialized || s_store.active) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    int target = pick_write_slot();
    if (target < 0) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_IO;
    }

    size_t slot_base = (size_t)target * s_store.slot_size;
    if (flash_erase_sector(slot_base) != ECHOBEAN_OFFLINE_OK) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_IO;
    }

    /* Old slot header (if overwritten) is now erased on flash -> invalidate in RAM */
    memset(&s_store.slots[target], 0, sizeof(s_store.slots[target]));

    s_store.active = true;
    s_store.active_slot = (uint32_t)target;
    s_store.active_seq = s_store.next_seq++;
    if (s_store.next_seq == 0) {
        s_store.next_seq = 1U;
    }
    s_store.active_len = 0;
    s_store.active_erased_until = ECHOBEAN_OFFLINE_SECTOR_SIZE;
    s_store.active_crc = 0xFFFFFFFFU;
    s_store.active_highlight = is_highlight;
    offline_unlock();
    return ECHOBEAN_OFFLINE_OK;
}

int echobean_offline_append_adpcm(const uint8_t *data, size_t len)
{
    offline_lock();
    if (!s_store.initialized || !s_store.active || (!data && len > 0)) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    if (len == 0) {
        offline_unlock();
        return 0;
    }

    size_t max_payload = s_store.slot_size - ECHOBEAN_OFFLINE_HEADER_SIZE;
    if (len > max_payload || s_store.active_len > max_payload - len) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_SLOT_FULL;
    }

    size_t slot_base = (size_t)s_store.active_slot * s_store.slot_size;
    size_t rel_start = ECHOBEAN_OFFLINE_HEADER_SIZE + s_store.active_len;
    size_t rel_end = rel_start + len;

    /* Erase flash sectors incrementally on demand (~35ms each, no multi-second stall) */
    while (s_store.active_erased_until < rel_end) {
        if (flash_erase_sector(slot_base + s_store.active_erased_until) != ECHOBEAN_OFFLINE_OK) {
            offline_unlock();
            return ECHOBEAN_OFFLINE_ERR_IO;
        }
        s_store.active_erased_until += ECHOBEAN_OFFLINE_SECTOR_SIZE;
    }

    if (flash_write(slot_base + rel_start, data, len) != ECHOBEAN_OFFLINE_OK) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_IO;
    }

    s_store.active_crc = crc32_update(s_store.active_crc, data, len);
    s_store.active_len += len;
    offline_unlock();
    return (int)len;
}

void echobean_offline_mark_highlight(void)
{
    offline_lock();
    if (s_store.initialized && s_store.active) {
        s_store.active_highlight = true;
    }
    offline_unlock();
}

int echobean_offline_commit_slot(void)
{
    offline_lock();
    if (!s_store.initialized || !s_store.active) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    if (s_store.active_len == 0) {
        s_store.active = false;
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_EMPTY;
    }

    offline_slot_header_t hdr;
    memset(&hdr, 0xFF, sizeof(hdr));
    hdr.magic = ECHOBEAN_OFFLINE_MAGIC;
    hdr.version = ECHOBEAN_OFFLINE_VERSION;
    hdr.flags = s_store.active_highlight ? OFFLINE_FLAG_HIGHLIGHT : 0U;
    hdr.seq = s_store.active_seq;
    hdr.sample_rate = ECHOBEAN_OFFLINE_SAMPLE_RATE;
    hdr.data_len = (uint32_t)s_store.active_len;
    hdr.crc32 = s_store.active_crc ^ 0xFFFFFFFFU;
    hdr.header_crc32 = crc32_calc((const uint8_t *)&hdr, 24U);

    size_t slot_base = (size_t)s_store.active_slot * s_store.slot_size;
    if (flash_write(slot_base, &hdr, sizeof(hdr)) != ECHOBEAN_OFFLINE_OK) {
        s_store.active = false;
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_IO;
    }

    slot_meta_t *meta = &s_store.slots[s_store.active_slot];
    meta->valid = true;
    meta->is_highlight = s_store.active_highlight;
    meta->seq = hdr.seq;
    meta->sample_rate = hdr.sample_rate;
    meta->data_len = hdr.data_len;
    meta->crc32 = hdr.crc32;

    uint32_t committed_next = (hdr.seq < UINT32_MAX) ? (hdr.seq + 1U) : 1U;
    if (s_store.next_seq < committed_next) {
        s_store.next_seq = committed_next;
    }
    persist_min_next_seq(committed_next);

    s_store.active = false;
    s_store.active_len = 0;

#ifdef ESP_PLATFORM
    ESP_LOGI(
        TAG,
        "Committed offline slot #%lu (seq=%lu, %lu B, hl=%d)",
        (unsigned long)s_store.active_slot,
        (unsigned long)meta->seq,
        (unsigned long)meta->data_len,
        meta->is_highlight ? 1 : 0);
#endif
    offline_unlock();
    return ECHOBEAN_OFFLINE_OK;
}

void echobean_offline_abort_slot(void)
{
    offline_lock();
    if (!s_store.initialized || !s_store.active) {
        offline_unlock();
        return;
    }
    /* Sector 0 header is still 0xFF, so slot remains uncommitted on flash */
    s_store.active = false;
    s_store.active_len = 0;
    offline_unlock();
}

int echobean_offline_peek_oldest(echobean_offline_slot_info_t *out_info)
{
    offline_lock();
    if (!s_store.initialized || !out_info) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    int oldest = find_oldest_valid_slot();
    if (oldest < 0) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_EMPTY;
    }

    const slot_meta_t *m = &s_store.slots[oldest];
    out_info->slot_index = (uint32_t)oldest;
    out_info->seq = m->seq;
    out_info->sample_rate = m->sample_rate;
    out_info->data_len = m->data_len;
    out_info->crc32 = m->crc32;
    out_info->is_highlight = m->is_highlight;
    offline_unlock();
    return ECHOBEAN_OFFLINE_OK;
}

int echobean_offline_read_chunk(
    uint32_t slot_index,
    size_t offset,
    uint8_t *out_buf,
    size_t len)
{
    offline_lock();
    if (!s_store.initialized || !out_buf || slot_index >= s_store.slot_count) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    const slot_meta_t *m = &s_store.slots[slot_index];
    if (!m->valid) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    if (len == 0 || offset >= m->data_len) {
        offline_unlock();
        return 0;
    }

    size_t available = (size_t)m->data_len - offset;
    size_t to_read = (len < available) ? len : available;
    size_t abs_offset = (size_t)slot_index * s_store.slot_size + ECHOBEAN_OFFLINE_HEADER_SIZE + offset;

    int rc = flash_read(abs_offset, out_buf, to_read);
    offline_unlock();
    return (rc == ECHOBEAN_OFFLINE_OK) ? (int)to_read : ECHOBEAN_OFFLINE_ERR_IO;
}

static int pop_slot_at_index(int slot_index)
{
    uint32_t popped_seq = s_store.slots[slot_index].seq;
    size_t slot_base = (size_t)slot_index * s_store.slot_size;
    if (flash_erase_sector(slot_base) != ECHOBEAN_OFFLINE_OK) {
        return ECHOBEAN_OFFLINE_ERR_IO;
    }
    memset(&s_store.slots[slot_index], 0, sizeof(s_store.slots[slot_index]));
    uint32_t next_after = (popped_seq < UINT32_MAX) ? (popped_seq + 1U) : 1U;
    persist_min_next_seq(next_after);
    if (s_store.next_seq < next_after) {
        s_store.next_seq = next_after;
    }
    return ECHOBEAN_OFFLINE_OK;
}

int echobean_offline_pop_oldest(void)
{
    offline_lock();
    if (!s_store.initialized) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    int oldest = find_oldest_valid_slot();
    if (oldest < 0) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_EMPTY;
    }
    int rc = pop_slot_at_index(oldest);
    offline_unlock();
    return rc;
}

int echobean_offline_pop_if_seq(uint32_t expected_seq)
{
    offline_lock();
    if (!s_store.initialized || expected_seq == 0U) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    int oldest = find_oldest_valid_slot();
    if (oldest < 0) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_EMPTY;
    }
    if (s_store.slots[oldest].seq != expected_seq) {
        offline_unlock();
        return ECHOBEAN_OFFLINE_ERR_INVALID;
    }
    int rc = pop_slot_at_index(oldest);
    offline_unlock();
    return rc;
}

void echobean_offline_touch_usb_sync(void)
{
#ifdef ESP_PLATFORM
    s_usb_sync_last_us = esp_timer_get_time();
#endif
}

bool echobean_offline_is_usb_sync_busy(uint32_t quiet_ms)
{
#ifdef ESP_PLATFORM
    int64_t last = s_usb_sync_last_us;
    if (last <= 0) {
        return false;
    }
    int64_t diff_ms = (esp_timer_get_time() - last) / 1000LL;
    return diff_ms >= 0 && diff_ms < (int64_t)quiet_ms;
#else
    (void)quiet_ms;
    return false;
#endif
}

bool echobean_offline_is_recording(void)
{
    return s_store.initialized && s_store.active;
}

size_t echobean_offline_active_bytes(void)
{
    return (s_store.initialized && s_store.active) ? s_store.active_len : 0U;
}

size_t echobean_offline_slot_capacity_bytes(void)
{
    if (!s_store.initialized || s_store.slot_size <= ECHOBEAN_OFFLINE_HEADER_SIZE) {
        return 0U;
    }
    return s_store.slot_size - ECHOBEAN_OFFLINE_HEADER_SIZE;
}
