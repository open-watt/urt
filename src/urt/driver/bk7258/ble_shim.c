/* Starts and stops Beken's Bluetooth LE controller, which needs the vendor's own headers. Built only with BK7258_WLAN=1. */
#include <common/bk_include.h>
#include "components/bluetooth/bk_ble.h"
#include "bluetooth_internal.h"
#include "bt_feature_config.h"
#include "bt_os_adapter.h"

extern int bk_bt_os_adapter_init(void);
extern int bk_bt_feature_init(void);
extern int bk_ble_reg_hci_raw_recv_callback(int (*receive)(const uint8_t *packet, uint16_t length));
extern int bk7258_ble_received(const uint8_t *packet, uint16_t length);

/* These two wait, so their caller must be a vendor task. */
int bk7258_ble_start(void)
{
    int result = bk_bt_os_adapter_init();
    if (result == 0)
        result = bk_bt_feature_init();
    if (result == 0)
        result = bluetooth_controller_init();
    if (result == 0)
        result = bk_ble_reg_hci_raw_recv_callback(bk7258_ble_received);
    return result;
}

int bk7258_ble_stop(void)
{
    return bluetooth_controller_deinit();
}
