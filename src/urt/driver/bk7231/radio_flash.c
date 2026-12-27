#include "include.h"
#include "drv_model_pub.h"
#include "BkDriverFlash.h"
#include "net_param_pub.h"
#include <stddef.h>

_Static_assert(BK_PARTITION_RF_FIRMWARE == 3, "BK7238 calibration partition ABI");
_Static_assert(offsetof(bk_logic_partition_t, partition_start_addr) == 8, "BK7238 partition offset ABI");

extern UINT32 urt_rf_read(char *buffer, UINT32 count, UINT32 address);

// The stock XH-WB3S loader places its RF table before the generic SDK default.
// Do not register the SDK flash driver. The calibration archive needs reads
// only, and must never change protection or erase the factory sectors.
static bk_logic_partition_t rf;
static DD_OPERATIONS ops = { .read = urt_rf_read };

int urt_rf_register(UINT32 address, UINT32 size)
{
    rf.partition_owner = BK_FLASH_EMBEDDED;
    rf.partition_description = "RF";
    rf.partition_start_addr = address;
    rf.partition_length = size;
    rf.partition_options = PAR_OPT_READ_EN | PAR_OPT_WRITE_DIS;
    return ddev_register_dev(FLASH_DEV_NAME, &ops) == DRV_SUCCESS;
}

bk_logic_partition_t *bk_flash_get_info(bk_partition_t partition)
{
    return partition == BK_PARTITION_RF_FIRMWARE ? &rf : NULL;
}

// OpenWatt has no vendor network settings partition. Report absence so the
// calibration library selects the RF table, without loading saved credentials.
UINT32 get_info_item(NET_INFO_ITEM item, UINT8 *a, UINT8 *b, UINT8 *c)
{
    return 0;
}
