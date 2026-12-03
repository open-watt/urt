#include "include.h"
#include "BkDriverFlash.h"
#include <stdint.h>

enum { ota_start = 0x12a000, ota_size = 0xa6000, reserve_size = 0x8000, sector_size = 4096 };

extern int urt_beken_flash_change(uint32_t address, const void *buffer, uint32_t length);

bool urt_beken_ota_layout_matches(void)
{
    const bk_logic_partition_t *part = bk_flash_get_info(BK_PARTITION_OTA);
    return part && part->partition_start_addr == ota_start && part->partition_length == ota_size;
}

int urt_beken_ota_flash_change(size_t offset, const void *buffer, size_t length)
{
    const size_t capacity = ota_size - reserve_size;
    if (offset >= capacity || length > capacity - offset ||
        (!buffer && (length != sector_size || offset % sector_size)))
        return -1;

    return urt_beken_flash_change(ota_start + offset, buffer, length);
}
