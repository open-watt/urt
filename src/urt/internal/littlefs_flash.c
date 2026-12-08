// littlefs block device for bare-metal parts: a region of the part's own flash,
// through the flash driver the chip exports.

#include <stdbool.h>
#include <stdint.h>

#include "lfs.h"

extern bool urt_flash_fs_region(uint32_t *address, uint32_t *size, uint32_t *erase_size);
extern bool urt_flash_read(uint32_t address, void *buffer, uint32_t size);
extern bool urt_flash_program(uint32_t address, const void *data, uint32_t size);
extern bool urt_flash_erase(uint32_t address, uint32_t size);

static uint32_t urt_lfs_base;

static int urt_lfs_bd_read(const struct lfs_config *c, lfs_block_t block, lfs_off_t off,
                           void *buffer, lfs_size_t size)
{
    return urt_flash_read(urt_lfs_base + block * c->block_size + off, buffer, size) ? 0 : LFS_ERR_IO;
}

static int urt_lfs_bd_prog(const struct lfs_config *c, lfs_block_t block, lfs_off_t off,
                           const void *buffer, lfs_size_t size)
{
    return urt_flash_program(urt_lfs_base + block * c->block_size + off, buffer, size) ? 0 : LFS_ERR_IO;
}

static int urt_lfs_bd_erase(const struct lfs_config *c, lfs_block_t block)
{
    return urt_flash_erase(urt_lfs_base + block * c->block_size, c->block_size) ? 0 : LFS_ERR_IO;
}

static int urt_lfs_bd_sync(const struct lfs_config *c)
{
    (void)c;
    return 0;
}

bool urt_littlefs_bd_init(struct lfs_config *config)
{
    uint32_t size, erase_size;
    if (!urt_flash_fs_region(&urt_lfs_base, &size, &erase_size))
        return false;

    config->read        = &urt_lfs_bd_read;
    config->prog        = &urt_lfs_bd_prog;
    config->erase       = &urt_lfs_bd_erase;
    config->sync        = &urt_lfs_bd_sync;
    config->block_size  = erase_size;
    config->block_count = size / erase_size;
    return true;
}
