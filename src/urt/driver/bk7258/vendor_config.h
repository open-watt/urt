/* Forced into each of Beken's sources ahead of its own includes, with the configuration their libraries were built
 * with. Built only with BK7258_WLAN=1. */
#define BK_MAC 1
#define BK_SUPPLICANT 1
#include "sdkconfig.h"

/* The Kconfig defaults that the shipped sdkconfig.h leaves out, although the libraries follow them. */
#define CONFIG_AP_VSIE 1
#define CONFIG_MAC_SFRAME_SOFTWARE_RETRY 1
#define CONFIG_PMF 1
#define CONFIG_RWNX_QOS_MSDU 1
#define CONFIG_RWNX_TD 1
#define CONFIG_WIFI_TX_RAW_ENABLE 1
#define CONFIG_WPA3 1
/* Four clients of the access point and the network that the station joins. */
#undef CONFIG_WIFI_MAC_SUPPORT_STAS_MAX_NUM
#define CONFIG_WIFI_MAC_SUPPORT_STAS_MAX_NUM 5
#define CONFIG_MSDU_RESV_HEAD_LENGTH 96
#define CONFIG_MSDU_RESV_TAIL_LENGTH 16
#define CONFIG_WIFI_KMSG_TASK_PRIO 3
#define CONFIG_WIFI_KMSG_TASK_STACK_SIZE 4096
#define CONFIG_WIFI_CORE_TASK_PRIO 2
#define CONFIG_WIFI_CORE_TASK_STACK_SIZE 4096
#undef CONFIG_SCAN_SPEED_LEVEL
#define CONFIG_SCAN_SPEED_LEVEL 3

/* Received frames are allocated one by one rather than from a pool. */
#define CONFIG_LWIP_MEM_TRX_DYNAMIC_EN 1
#undef CONFIG_MEM_DEBUG
/* The headers lack the ranging messages. */
#undef CONFIG_WIFI_FTM

#include <common/bk_typedef.h>
#include "rwnx_version.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef __BYTE_ORDER
#define __LITTLE_ENDIAN 1234
#define __BIG_ENDIAN 4321
#define __BYTE_ORDER __LITTLE_ENDIAN
#endif
