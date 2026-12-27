// Keep UART on the native GDMA driver. The MAC owns a separate DMA engine.
#include "sys_config_bk7238.h"
#undef CFG_GENERAL_DMA
#define CFG_GENERAL_DMA 0
