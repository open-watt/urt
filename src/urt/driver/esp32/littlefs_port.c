// littlefs on Espressif: the block device is esp_partition_* directly, which is
// why nothing here needs IDF's VFS or newlib (see the SPIFFS shim in idf_shim.c).

#include "esp_partition.h"

#include "lfs.h"

extern void urt_watchdog_feed(void);

static const esp_partition_t *urt_lfs_partition;

static int urt_lfs_bd_read(const struct lfs_config *c, lfs_block_t block, lfs_off_t off,
                           void *buffer, lfs_size_t size)
{
    urt_watchdog_feed();
    esp_err_t result = esp_partition_read(urt_lfs_partition, block * c->block_size + off, buffer, size);
    urt_watchdog_feed();
    return result == ESP_OK ? 0 : LFS_ERR_IO;
}

static int urt_lfs_bd_prog(const struct lfs_config *c, lfs_block_t block, lfs_off_t off,
                           const void *buffer, lfs_size_t size)
{
    urt_watchdog_feed();
    esp_err_t result = esp_partition_write(urt_lfs_partition, block * c->block_size + off, buffer, size);
    urt_watchdog_feed();
    return result == ESP_OK ? 0 : LFS_ERR_IO;
}

static int urt_lfs_bd_erase(const struct lfs_config *c, lfs_block_t block)
{
    urt_watchdog_feed();
    esp_err_t result = esp_partition_erase_range(urt_lfs_partition, block * c->block_size, c->block_size);
    urt_watchdog_feed();
    return result == ESP_OK ? 0 : LFS_ERR_IO;
}

static int urt_lfs_bd_sync(const struct lfs_config *c)
{
    (void)c;
    return 0;   // esp_partition writes are synchronous
}

bool urt_littlefs_bd_init(struct lfs_config *config)
{
    urt_lfs_partition = esp_partition_find_first(ESP_PARTITION_TYPE_DATA,
                                                ESP_PARTITION_SUBTYPE_ANY, "storage");
    if (!urt_lfs_partition)
        return false;

    config->read        = &urt_lfs_bd_read;
    config->prog        = &urt_lfs_bd_prog;
    config->erase       = &urt_lfs_bd_erase;
    config->sync        = &urt_lfs_bd_sync;
    config->block_size  = urt_lfs_partition->erase_size;
    config->block_count = urt_lfs_partition->size / urt_lfs_partition->erase_size;
    return true;
}
