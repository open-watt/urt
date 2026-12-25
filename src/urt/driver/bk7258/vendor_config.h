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

#ifdef CONFIG_SOC_BK7239XX
#undef CONFIG_SARADC_V1P1
#undef CONFIG_XTAL_FREQ_26M
#define CONFIG_AP_DRIFT_STATISTIC_CNT 3
#define CONFIG_ARP_FAIL_TRIG_NULL 1
#define CONFIG_BSS_MAX_COUNT 64
#define CONFIG_DEFAULT_COUNTRY_CODE "00"
#define CONFIG_DEFAULT_SPECIAL_TX_TID 0
#define CONFIG_DEFAULT_TD_WIN 60
#define CONFIG_DEFAULT_TX_TID 0
#define CONFIG_DPD_CALI 1
#define CONFIG_DPD_CALI_GROUP 8
#define CONFIG_DYNAMIC_TD_LEARN 5
#define CONFIG_DYNAMIC_TD_LEVEL2 2
#define CONFIG_DYNAMIC_TD_RUN 20
#define CONFIG_FIXED_KEEPALIVE_PERIOD 30
#define CONFIG_FT_TXPWR_CAL 1
#define CONFIG_IO_MATRIX_VER2_0 1
#define CONFIG_KEEP_ALIVE_RETRY_CNT 3
#define CONFIG_LISTEN_INTERVAL_THRESHOLD 307200
#define CONFIG_MAC_LONG_RETRY 240
#define CONFIG_MAC_SHORT_RETRY 240
#define CONFIG_PM_DSSS_ONLY 1
#define CONFIG_RX_OPTIMIZE 1
#define CONFIG_ASSERT_REBOOT 1
#define CONFIG_SARADC_V1P2 1
#define CONFIG_SARADC_V1P2_COMPATIBLE_MODE 1
#define CONFIG_SPE 1
#define CONFIG_SUPPORT_IO_MATRIX 1
#define CONFIG_TD_REDUCE_INTV 20
#define CONFIG_TZ 1
#define CONFIG_UPDATE_POWER_WITH_RSSI 1
#define CONFIG_VIF_MGMT_KEEP_ALIVE_TO_DUR 10000
#define CONFIG_WIFI5 1
#define CONFIG_WIFI6 1
#define CONFIG_WIFI6_IP_DEBUG 1
#define CONFIG_WIFI_BAND_5G 1
#define CONFIG_WIFI_COEX_DUR 35
#define CONFIG_WIFI_MONITOR 1
#define CONFIG_WIFI_NULL_FRAME_WITH_SN 1
#endif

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
