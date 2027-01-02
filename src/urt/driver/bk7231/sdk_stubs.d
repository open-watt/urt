module urt.driver.bk7231.sdk_stubs;

version (Beken):
version (unittest):

extern(C) nothrow @nogc:

__gshared void* pxCurrentTCB;
__gshared uint ulCriticalNesting;
__gshared bool tapped;
__gshared bool deliver_on_schedule;
__gshared uint logins_queued;

void urt_wifi_login_sent(bool delivered);

void confirm_logins(bool delivered)
{
    for (; logins_queued; --logins_queued)
        urt_wifi_login_sent(delivered);
}

void bk_misc_check_start_type()
{
}

void bk_misc_init_start_type()
{
}

int bk_misc_get_start_type()
    => -1;

int bk_wlan_set_channel(int)
{
    return 0;
}

void bk_wlan_register_monitor_cb(void*)
{
}

int bk_wlan_stop_monitor()
{
    return 0;
}

version (BekenNative) {}
else
{
    void bk_trap_dabt()
    {
    }

    void bk_trap_pabt()
    {
    }

    void bk_trap_resv()
    {
    }

    void bk_trap_udef()
    {
    }
}

void calibration_main()
{
}

uint cfg_param_init()
{
    return 0;
}

version (BekenNative)
{
    uint drv_model_init() => 0;
    uint manual_cal_load_adc_cali_flash() => 0;
    uint manual_cal_load_temp_tag_flash() => 0;
    int power_save_dtim_disable() => 0;
    int urt_rf_register(uint, uint) => 1;
    int urt_rw_transfer_four_address(ubyte, ubyte, void*, uint) => 0;
    ubyte urt_rw_rx_station() => 0;
    bool urt_rw_rx_four_address() => false;
    void* os_zalloc(size_t) => null;
    ubyte manual_cal_get_ble_pwr_idx(ubyte) => 0;
    __gshared ubyte[6] common_default_bdaddr;
    version (BK7238)
        __gshared ubyte[0x1d68] ex_mem;
    __gshared ubyte tx_pwr_idx;
    void ble_clk_power_up(uint) {}
    void ble_coex_set_pta(bool) {}
    void ble_set_power_up(uint) {}
    void ble_switch_rf_to_wifi() {}
    void ble_sys_mode_init(ubyte) {}
    void bk_wlan_user_reset_rf_wakeup() {}
    void bk_wlan_user_set_rf_wakeup() {}
    void cal_init() {}
    void mpb_init() {}
    void power_save_keep_timer_real_handler() {}
    void power_save_keep_timer_set() {}
    void power_save_keep_timer_stop() {}
    void power_save_rf_dtim_manual_do_wakeup() {}
    void power_save_wait_timer_real_handler() {}
    void power_save_wait_timer_start() {}
    void ps_clear_mac_reset_prevent() {}
    void ps_set_mac_reset_prevent() {}
    void os_free(void*) {}
    void radio_icu_init() {}
    void rwble_isr() {}
    void rwip_dyn_heap_free() {}
    void rwip_init(uint) {}
    void rwip_isr() {}
    void rwip_schedule() {}
}
else
    void drv_model_init() {}
void sctrl_init() {}
void wdt_init() {}
void gpio_init() {}
void flash_init() {}
void bk_timer_init() {}
void saradc_init() {}
void sctrl_sta_ps_init() {}
version (BK7231N)
    void gdma_init() {}

uint func_init_basic()
{
    return 0;
}

void ke_evt_core_scheduler()
{
    if (deliver_on_schedule)
        confirm_logins(true);
    deliver_on_schedule = false;
}

void ke_evt_none_core_scheduler()
{
}

void manual_cal_load_bandgap_calm()
{
}

uint manual_cal_load_default_txpwr_tab(uint)
{
    return 0;
}

void manual_cal_load_lpf_iq_tag_flash()
{
}

uint manual_cal_load_txpwr_tab_flash()
{
    return 0;
}

void manual_cal_load_xtal_tag_flash()
{
}

void mr_kmsg_init()
{
}

int urt_rw_add_if(void*)
{
    return 0;
}

int urt_rw_disconnect(ubyte, ushort)
{
    return 0;
}

byte urt_rw_get_rssi()
{
    return 0;
}

void urt_rw_mac_quiesce()
{
    confirm_logins(true);
}

void urt_rw_monitor_start(ubyte)
{
}

void urt_rw_tap(bool enable)
{
    tapped = enable;
}

int urt_rw_mac_step(uint)
{
    return 0;
}

int urt_rw_scan(ubyte, void*, ubyte)
{
    return 0;
}

int urt_rw_transfer(ubyte, void*, uint)
{
    return 0;
}

int urt_rw_send_login(ubyte, void*, uint)
{
    ++logins_queued;
    return 0;
}

int urt_rw_key_add_ccmp(ubyte, ubyte, ubyte, void*, ubyte, void*)
{
    return 0;
}

int urt_rw_control_port(ubyte, int)
{
    return 0;
}

void rwnx_cal_initial_calibration()
{
}

int urt_rw_receive()
{
    return 0;
}

void rwnxl_init()
{
}

void rxl_cntrl_evt(int)
{
}

void set_printf_port(ubyte)
{
}

void vTaskSwitchContext()
{
}

void wifi_get_mac_address(void*, ubyte)
{
}
