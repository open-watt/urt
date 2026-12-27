// Keep UART on the native driver. The MAC owns a separate DMA engine.
#include BEKEN_SYS_CONFIG
#undef CFG_GENERAL_DMA
#define CFG_GENERAL_DMA 0
#ifndef CFG_LOW_VOLTAGE_PS
#define CFG_LOW_VOLTAGE_PS 0
#endif
