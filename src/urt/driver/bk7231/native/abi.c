#include <stddef.h>
#include "rtos_pub.h"

_Static_assert(sizeof(beken_timer_t) == 16, "periodic timer");
_Static_assert(offsetof(beken_timer_t, state) == 12, "periodic state");
_Static_assert(sizeof(beken2_timer_t) == 24, "oneshot timer");
_Static_assert(offsetof(beken2_timer_t, state) == 16, "oneshot state");
_Static_assert(offsetof(beken2_timer_t, beken_magic) == 20, "oneshot magic");
_Static_assert(BEKEN_MAGIC_WORD == 0xbaba7231U, "magic");
_Static_assert(BEKEN_TIMER_INIT == 0, "initial state");
_Static_assert(BEKEN_NEVER_TIMEOUT == 0xffffffffU, "forever");
_Static_assert(sizeof(beken_semaphore_t) == 4, "semaphore");
_Static_assert(sizeof(beken_thread_t) == 4, "thread");
_Static_assert(sizeof(beken_queue_t) == 4, "queue");
#include "fake_clock_pub.h"
#include "rw_pub.h"
_Static_assert(FCLK_DURATION_MS == 2, "fclk ticks");
_Static_assert(sizeof(SCAN_RST_ITEM_T) == 64, "scan stride");
_Static_assert(offsetof(SCAN_RST_ITEM_T, level) == 44, "scan signal");
_Static_assert(offsetof(SCAN_RST_ITEM_T, security) == 48, "scan security");

// The controller's RF request paths query LV_PS_ENABLED before calling
// power_save_ble_lv_cb. The linked Wi-Fi SDK selects that callback at
// compile time in ble_main.c and ble_rf_port.c, with no runtime selector.
#include <stdbool.h>
bool lv_ps_mode_get_en(void)
{
    return CFG_LOW_VOLTAGE_PS != 0;
}

#if CFG_SOC_NAME == SOC_BK7231N
// uRT never puts the MCU to sleep, so the MAC clock needs no catch-up ticks.
UINT32 bk_unconditional_sleep_mode_get(void)
{
    return 0;
}

UINT32 fclk_update_tick(UINT32 tick)
{
    return 0;
}
#endif
