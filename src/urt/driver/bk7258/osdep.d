/// The operating system and chip services Beken's Wi-Fi libraries and their host sources call.
///
/// Their threads run as vendor tasks and their timers fire from the timer interrupt into a dedicated timer task. One
/// RTOS tick is one millisecond. The C half, vendor_stdio.c, formats their text. Power saving, the vendor's settings
/// partition and its factory test modes are left out: those calls succeed and do nothing, or report nothing stored.
module urt.driver.bk7258.osdep;

version (BK7258Wlan):

import urt.driver.baremetal.heap : c_free = free, c_malloc = malloc, c_calloc = calloc, c_realloc = realloc;
import urt.driver.bk7258 : SysReg, sys_read, sys_write;
import urt.driver.bk7258.adc : sampler_read, sampler_start, sampler_stop;
import urt.driver.bk7258.wifi : signal;
import urt.driver.bk7258.wlan_link : mac_address;
import urt.driver.irq : irq_global_disable, irq_global_set, irq_handler_set, irq_line_disable, irq_line_enable, irq_critical;
import urt.driver.timer : TimerRequest, oneshot_set, timer_cancel;
version (StockFreeRTOS) import urt.driver.freertos.vendor_tasks;
else import urt.driver.vendor_tasks;
import urt.driver.wifi : WifiVif;
import urt.log : writeDebug, writeWarning;
import urt.mem : memcmp, memcpy, memmove, memset;
import urt.mem.alloc : alloc, free;
import urt.time : getTime, get_time, msecs;

nothrow @nogc:


extern(C):

// Threads.

alias ThreadEntry = extern(C) void function(void*) nothrow @nogc;

int rtos_create_thread(size_t* handle, ubyte priority, const(char)* name, ThreadEntry entry, uint stack_bytes, void* context)
{
    if (in_interrupt())
        return failed;
    // The vendor numbers priorities downwards from 0, the most urgent.
    const level = 9 - (priority > 9 ? 9 : priority);
    version (StockFreeRTOS)
        return task_create(entry, name, stack_bytes, context, level + 1, cast(Task**)handle) ? ok : failed;
    else
    {
        auto task = task_create(entry, name, stack_bytes, context, level);
        if (handle)
            *handle = task_token(task);
        return task ? ok : failed;
    }
}

int rtos_create_sram_thread(size_t* handle, ubyte priority, const(char)* name, ThreadEntry entry, uint stack_bytes, void* context)
    => rtos_create_thread(handle, priority, name, entry, stack_bytes, context);

int rtos_delete_thread(size_t* handle)
{
    version (StockFreeRTOS)
        return task_stop(cast(Task**)handle) ? ok : failed;
    else
    {
        if (in_interrupt())
            return failed;
        auto task = handle ? task_by_token(*handle) : null;
        if (handle)
            *handle = 0;
        if (!task && (handle || !in_task()))
            return failed;
        task_stop(task);
        return ok;
    }
}

bool rtos_is_current_thread(size_t* handle)
{
    version (StockFreeRTOS)
        return handle && *handle && *handle == cast(size_t)current_task();
    else
        return handle && in_task() && *handle == task_token(current_task());
}

int rtos_delay_milliseconds(uint ms)
{
    if (may_wait())
        task_sleep(cast(int)ms);
    else
        bk_delay_us(ms * 1000);
    return ok;
}


// Queues, semaphores and mutexes. Each handle is a pointer the caller owns.

int rtos_init_queue(Queue** queue, const(char)*, uint message_bytes, uint capacity)
{
    auto created = queue_create(message_bytes, capacity);
    auto guard = irq_critical();
    *queue = created;
    return *queue ? ok : failed;
}

int rtos_deinit_queue(Queue** queue)
{
    version (StockFreeRTOS)
        return retire(queue) ? ok : failed;
    else
    {
        if (in_interrupt())
            return failed;
        typeof(*queue) retired;
        {
            auto guard = irq_critical();
            retired = *queue;
            *queue = null;
        }
        if (retired)
            queue_delete(retired);
        return ok;
    }
}

int rtos_push_to_queue(Queue** queue, void* message, uint timeout)
    => queue_push(queue, message, timeout, false);

int rtos_push_to_queue_front(Queue** queue, void* message, uint timeout)
    => queue_push(queue, message, timeout, true);

int rtos_pop_from_queue(Queue** queue, void* message, uint timeout)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(queue);
        return object && queue_read(object, message, wait_ms(timeout), !may_wait()) ? ok : failed;
    }
    else
    {
        return *queue && queue_read(*queue, message, wait_ms(timeout), !may_wait()) ? ok : failed;
    }
}

bool rtos_is_queue_empty(Queue** queue)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(queue);
        return !object || queue_is_empty(object);
    }
    else return !*queue || queue_is_empty(*queue);
}

bool rtos_is_queue_full(Queue** queue)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(queue);
        return !object || queue_is_full(object);
    }
    else
    {
        auto guard = irq_critical();
        return !*queue || (*queue).ring.available() < (*queue).width;
    }
}

int rtos_init_semaphore(Semaphore** sem, int maximum)
{
    version (StockFreeRTOS) auto created = semaphore_create(maximum);
    else
    {
        auto created = alloc!Semaphore();
        if (created)
            created.maximum = maximum;
    }
    auto guard = irq_critical();
    *sem = created;
    return created ? ok : failed;
}

int rtos_deinit_semaphore(Semaphore** sem)
{
    version (StockFreeRTOS)
        return retire(sem) ? ok : failed;
    else
    {
        if (in_interrupt())
            return failed;
        typeof(*sem) retired;
        {
            auto guard = irq_critical();
            retired = *sem;
            *sem = null;
        }
        if (retired)
            semaphore_delete(retired);
        return ok;
    }
}

int rtos_get_semaphore(Semaphore** sem, uint timeout)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(sem);
        return object && semaphore_wait(object, may_wait() ? wait_ms(timeout) : 0) ? ok : failed;
    }
    else
    {
        return *sem && semaphore_wait(*sem, may_wait() ? wait_ms(timeout) : 0) ? ok : failed;
    }
}

int rtos_set_semaphore(Semaphore** sem)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(sem);
        return object && semaphore_signal(object) ? ok : failed;
    }
    else
    {
        if (!*sem || !semaphore_signal(*sem))
            return failed;
        wake_from_interrupt();
        return ok;
    }
}

int rtos_init_mutex(Mutex** mutex)
{
    version (StockFreeRTOS) auto created = mutex_create();
    else auto created = alloc!Mutex();
    auto guard = irq_critical();
    *mutex = created;
    return *mutex ? ok : failed;
}

int rtos_deinit_mutex(Mutex** mutex)
{
    version (StockFreeRTOS)
        return retire(mutex) ? ok : failed;
    else
    {
        if (in_interrupt())
            return failed;
        typeof(*mutex) retired;
        {
            auto guard = irq_critical();
            retired = *mutex;
            *mutex = null;
        }
        if (retired)
            mutex_delete(retired);
        return ok;
    }
}

int rtos_lock_mutex(Mutex** mutex)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(mutex);
        return object && mutex_lock(object) ? ok : failed;
    }
    else
    {
        if (!*mutex || !mutex_lock(*mutex))
            return failed;
        return ok;
    }
}

int rtos_unlock_mutex(Mutex** mutex)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(mutex);
        return object && mutex_unlock(object) ? ok : failed;
    }
    else
    {
        if (!*mutex)
            return failed;
        mutex_unlock(*mutex);
        return ok;
    }
}


// Critical sections. The vendor restores whatever the matching call returned, so they nest.

uint rtos_disable_int() => irq_global_disable();
void rtos_enable_int(uint level) { irq_global_set(cast(bool)level); }
uint rtos_enter_critical() => irq_global_disable();
void rtos_exit_critical(uint level) { irq_global_set(cast(bool)level); }
bool rtos_is_in_interrupt_context() => in_interrupt();

bool rtos_local_irq_disabled()
{
    uint masked;
    asm nothrow @nogc { "mrs %0, primask" : "=r" (masked); }
    return masked != 0;
}


// Timers. The periodic kind passes its one argument, the one-shot kind both of its own; the caller owns the struct.

struct beken_timer_t
{
    VendorTimer* handle;
    void* callback;
    void* argument;
}

struct beken2_timer_t
{
    VendorTimer* handle;
    void* callback;
    void* left_argument;
    void* right_argument;
    uint magic;
}

int rtos_init_timer(beken_timer_t* timer, uint ms, void* callback, void* argument)
{
    timer.callback = callback;
    timer.argument = argument;
    timer.handle = create_timer(ms, true, callback, argument, null);
    return timer.handle ? ok : failed;
}

int rtos_start_timer(beken_timer_t* timer) => arm(timer.handle);
int rtos_reload_timer(beken_timer_t* timer) => arm(timer.handle);
int rtos_stop_timer(beken_timer_t* timer) => stop(timer.handle);
bool rtos_is_timer_running(beken_timer_t* timer) => timer.handle && timer.handle.active;

int rtos_deinit_timer(beken_timer_t* timer)
{
    delete_timer(timer.handle);
    timer.handle = null;
    return ok;
}

int rtos_init_oneshot_timer(beken2_timer_t* timer, uint ms, void* callback, void* left, void* right)
{
    timer.callback = callback;
    timer.left_argument = left;
    timer.right_argument = right;
    timer.magic = 0xbaba_7231;
    timer.handle = create_timer(ms, false, callback, left, right);
    return timer.handle ? ok : failed;
}

int rtos_start_oneshot_timer(beken2_timer_t* timer) => arm(timer.handle);
int rtos_oneshot_reload_timer(beken2_timer_t* timer) => arm(timer.handle);
int rtos_stop_oneshot_timer(beken2_timer_t* timer) => stop(timer.handle);
bool rtos_is_oneshot_timer_running(beken2_timer_t* timer) => timer.handle && timer.handle.active;

int rtos_deinit_oneshot_timer(beken2_timer_t* timer)
{
    delete_timer(timer.handle);
    timer.handle = null;
    return ok;
}


// Time. The always-on counter runs at 32 kHz.

uint rtos_get_time() => cast(uint)(get_time() - typeof(get_time())()).as!"msecs";
uint bk_get_tick() => rtos_get_time();
uint bk_get_ticks_per_second() => 1000;
uint rtos_get_ms_per_tick() => 1;
ulong bk_aon_rtc_get_current_tick(uint) => (getTime() - typeof(getTime())()).as!"usecs" * 32 / 1000;
float bk_rtc_get_ms_tick_count() => 32;
ulong bk_aon_rtc_get_us() => (getTime() - typeof(getTime())()).as!"usecs";
ulong bk_aon_rtc_us_to_tick(ulong us) => us * 32 / 1000;
ulong bk_aon_rtc_tick_to_us(ulong ticks) => ticks * 1000 / 32;

void bk_delay_us(uint us)
{
    immutable end = getTime() + msecs(0) + usecs_of(us);
    while (getTime() < end)
    {}
}

// Roughly the vendor's counting loop at its default clock.
void delay(int units) { bk_delay_us(units * 5); }


// Memory.

void* os_malloc(size_t size) => c_malloc(size);
void* os_zalloc(size_t size) => c_calloc(1, size);
void os_free(void* p) { c_free(p); }
void* os_realloc(void* p, size_t size) => c_realloc(p, size);
void* os_malloc_debug(const(char)*, int, size_t size, int clear) => clear ? c_calloc(1, size) : c_malloc(size);
void os_free_debug(const(char)*, int, void* p) { c_free(p); }
size_t rtos_get_free_heap_size() => free_bytes();
void* os_memcpy(void* to, const(void)* from, uint n) => memcpy(to, from, n);
void* os_memmove(void* to, const(void)* from, uint n) => memmove(to, from, n);
void* os_memset(void* p, int value, uint n) => memset(p, value, n);
int os_memcmp(const(void)* a, const(void)* b, uint n) => memcmp(a, b, n);
int dma_memcpy(void* to, const(void)* from, uint n) { memcpy(to, from, n); return ok; }


// Interrupt lines, by number.

int bk_int_isr_register(uint line, void* handler, void*)
{
    irq_handler_set(line, cast(void function(uint) nothrow @nogc)handler);
    irq_line_enable(line);
    return ok;
}


// Power domains and clocks. Once on, the radio stays on.

int bk_pm_module_vote_power_ctrl(uint domain, uint off)
{
    enum uint phy = 10, first_nested = 20;      // nested domains are numbered from 20 times their parent's

    if (off)
        return ok;
    if (domain < 16)
        power_on(domain);
    else if (domain >= first_nested)
        power_on(domain / first_nested);
    if (domain == phy)
        phy_ready = true;
    else if (domain / first_nested == phy && !phy_ready)
    {
        phy_ready = true;
        phy_wakeup_reinit(domain % first_nested == 1);
        phy_restarted = true;
    }
    return ok;
}

int bk_pm_module_power_state_get(uint domain) => sys_read(SysReg.power) >> (domain < 16 ? domain : domain / 20) & 1;

int bk_pm_clock_ctrl(uint clock, uint on)
{
    auto guard = irq_critical();
    immutable bit = 1u << clock;
    sys_write(SysReg.clock_enable, on ? sys_read(SysReg.clock_enable) | bit : sys_read(SysReg.clock_enable) & ~bit);
    return ok;
}

bool bk_pm_phy_reinit_flag_get() => phy_restarted;
void bk_pm_phy_reinit_flag_clear() { phy_restarted = false; }
int bk_pm_module_vote_cpu_freq(uint, uint) => ok;
int bk_pm_module_vote_sleep_ctrl(uint, uint, uint) => ok;
uint bk_pm_lpo_src_get() => 0;      // the crystal, divided
int bk_pm_sleep_register_cb(uint, uint, void*, void*) => ok;
int pm_extern32k_register_cb(void*) => ok;
void sys_hal_enter_low_analog() {}
void sys_hal_exit_low_analog() {}
void sys_hal_set_ioldo_lp(uint) {}
int bk_wdt_stop() => ok;
void bk_pm_wifi_rtc_set(uint, void*) {}
void bk_pm_wifi_rtc_clear() {}
int bk_pm_wakeup_source_set(uint, void*) => ok;
int bk_pm_wakeup_source_clear(uint, void*) => ok;
int bk_alarm_register(uint, void*) => ok;
int bk_alarm_unregister(uint, const(ubyte)*) => ok;
uint sys_hal_get_bootup_restore_time_us() => 0;
uint sys_hal_get_low_voltage_wakeup_time_us() => 0;
void sys_hal_set_low_voltage_wakeup_time_us(uint) {}
uint sys_hal_get_low_voltage_sleep_duration_us() => 0;
void sys_hal_set_low_voltage_sleep_duration_us(uint) {}
uint bk_misc_get_reset_reason() => 0;


// Calibration inputs. The factory left none in flash here, so the PHY calibrates itself at each start.

bool ate_is_enabled() => false;
int bk_flash_read_bytes(uint, void* p, uint n) { memset(p, 0xff, n); return ok; }
int bk_flash_write_bytes(uint, const(void)*, uint) => failed;
int bk_flash_erase_sector(uint) => failed;
int bk_flash_set_protect_type(uint) => ok;
void* bk_flash_partition_get_info(uint) => null;
bool temp_detect_is_init() => false;
int temp_detect_init(uint) => ok;
int temp_detect_deinit() => ok;
int temp_detect_get_temperature(uint*) => failed;
int volt_single_get_current_voltage(uint*) => failed;
int bk_sensor_set_current_temperature(float) => ok;
version (BK7239N)
{
    int bk_adc_channel_init(const(AdcSettings)* settings)
    {
        sampler_start(settings.channel, settings.clock * 26, settings.steady);
        return ok;
    }

    int bk_adc_channel_raw_read(uint, ushort* buffer, uint count, uint timeout) => bk_adc_read_raw(buffer, count, timeout);
    int bk_adc_channel_deinit(uint) => bk_adc_stop();

    // The library that checks the part number reads it straight from OTP.
    int bk_otp_activate(uint)
    {
        import urt.driver.bk7258.identity : otp_enable;
        otp_enable();
        return ok;
    }

    int bk_otp_deactivate(uint) => ok;
}

int bk_adc_acquire() => ok;
int bk_adc_release() => ok;
int bk_adc_init(uint) => ok;
int bk_adc_deinit(uint) => ok;
int bk_adc_enable_bypass_clalibration() => ok;

int bk_adc_set_config(const(AdcSettings)* settings)
{
    sampler_start(settings.channel, settings.clock, settings.steady);
    return ok;
}

int bk_adc_start() => ok;

int bk_adc_stop()
{
    sampler_stop();
    return ok;
}

int bk_adc_read_raw(ushort* buffer, uint count, uint timeout)
    => sampler_read(buffer[0 .. count], timeout) ? ok : failed;

float saradc_calculate(ushort) => 0;
float bk_adc_data_calculate(ushort, ubyte) => 0;
int bk_sensor_register_temperature_callback(void*) => ok;
int bk_sensor_unregister_temperature_callback(void*) => ok;
int bk_sensor_set_enable_temperature(int) => ok;
__gshared uint g_saradc_flag;


// What the vendor keeps in its settings, network and Bluetooth modules.

uint get_info_item(uint, void*, void*, void*) => 0;
uint save_info_item(uint, void*, void*, void*) => 0;
uint get_net_info(uint, void*, void*, void*) => 0;
uint save_net_info(uint, void*, void*, void*) => 0;
int net_wlan_add_netif(void*) => ok;
int net_wlan_remove_netif(void*) => ok;
void net_begin_send_arp_reply(bool, bool) {}
void sta_ip_mode_set(int) {}
void sta_ip_down() {}
void uap_ip_start() {}
void uap_ip_down() {}
void* dhcp_lookup_mac(void*) => null;
const(char)* ip4addr_ntoa(const(void)*) => "";
int ip4addr_aton(const(char)*, void*) => 0;
int lwip_socket(int, int, int) => -1;
int lwip_sendto(int, const(void)*, size_t, int, const(void)*, uint) => -1;
int lwip_close(int) => -1;
uint lwip_htonl(uint v) => v << 24 | (v & 0xff00) << 8 | (v >> 8 & 0xff00) | v >> 24;
ushort lwip_htons(ushort v) => cast(ushort)(v << 8 | v >> 8);
uint ble_in_dut_mode() => 0;
void bk_reboot() { assert(false, "restart requested by the radio library"); }
void bluetooth_rf_test_mode_retrig() {}
void txpwr_max_set_bt_polar() {}
ubyte get_tx_pwr_idx() => 0;
uint ddev_control(uint, uint, void*) => 0;
int gpio_dev_map(uint, uint) => ok;
int gpio_dev_unmap(uint) => ok;
int gpio_dev_unprotect_map(uint, uint) => ok;
int gpio_dev_unprotect_unmap(uint) => ok;


// What the vendor's own supplicant and Wi-Fi settings would answer.

int bk_get_mac(ubyte* mac, uint kind)
{
    mac[0 .. 6] = mac_address(kind == 2 ? WifiVif.ap : WifiVif.sta);
    return ok;
}

int bk_wifi_sta_get_mac(ubyte* mac)
    => bk_get_mac(mac, 1);

int bk_wifi_get_wifi_media_mode_config(bool* on) { *on = false; return ok; }
int bk_wifi_get_video_quality_config(ubyte* quality) { *quality = 0; return ok; }
int bk_wifi_get_mgmt_rty_num(uint* retries) { *retries = 7; return ok; }
int bk_wifi_get_data_rty_num(uint* retries) { *retries = 7; return ok; }
int bk_wifi_get_min_rsv_mem(ushort* bytes) { *bytes = 12_000; return ok; }
int bk_wifi_get_tx_raw_ac(ubyte* category) { *category = 0; return ok; }
int bk_wifi_get_tx_raw_timeout(ushort* ms) { *ms = 0; return ok; }
bool bk_wifi_get_block_bcmc_en() => false;
uint bk_wifi_get_vendor_ie_type() => 0;
ubyte bk_wifi_get_vendor_ie_oui_len() => 0;
int bk_wifi_get_vendor_ie_cb_internal(void*, uint, ushort, ubyte) => ok;
void bk_wifi_csi_info_cb(void*) {}
void* wifi_monitor_get_cb() => null;
int rx_mgmt_filter(ushort, void*, ushort, byte, void*) => 0;
bool sta_check_user_is_11b_1mbps_supported() => false;
uint bk_sta_cipher_is_open() => 0;
void bk_wlan_ap_set_channel_config(ubyte) {}
bool is_wpah_queue_full() => false;
void wpa_clear_scan_results() {}
int wpa_ctrl_request_async(int, void*) => 0;
int get_security_type_from_ie(ubyte*, int, ushort) => 0;
int ke_l2_packet_rx(ubyte*, int, int) => 0;
int ke_mgmt_packet_rx(ubyte*, int, int) => 0;
int bk_work_init(void*, void*, void*) => ok;
int bk_work_sched(void*, uint) => ok;
int bk_trigger_mqttping() => ok;
int bk_event_post(uint, int, void*, size_t, uint) => ok;
void bk_wlan_dhcp_timeout() {}
int bk_wifi_bcn_miss_cb() => 0;
ubyte bk_wifi_get_scan_policy() => 1;      // all channels
const(char)* wpa_ssid_txt(const(ubyte)*, size_t) => "";
__gshared bool g_wifi_enable_flag = true;
int bk_get_phy_libs_commit_id() => 0;
int bk_get_phy_libs_build_time() => 0;
int bk_get_phy_libs_build_date() => 0;

ubyte* get_ie(ubyte* list, int length, uint id)
{
    while (length >= 2 && length >= 2 + list[1])
    {
        if (list[0] == id)
            return list;
        const size = 2 + list[1];
        length -= size;
        list += size;
    }
    return null;
}


// Text from the C half. The vendor's levels run from 1, errors, to 5, and its warnings are routine.

void bk7258_wlan_print(int level, const(char)* tag, const(char)* text, size_t length)
{
    while (length && (text[length - 1] == '\n' || text[length - 1] == '\r'))
        --length;
    if (length && level <= 1)
        writeWarning("wlan: ", text[0 .. length]);
    else if (length)
        writeDebug("wlan: ", text[0 .. length]);
}

noreturn bk7258_wlan_assert(const(char)* text, size_t length)
{
    assert(false, text[0 .. length]);
}


// Failures.

__gshared uint __stack_chk_guard = 0x3f1c_a59e;

void __stack_chk_fail() { assert(false, "stack overflow in the Wi-Fi libraries"); }
void rtos_regist_wifi_dump_hook(void*) {}
void bk_system_dump() { assert(false, "Wi-Fi library assertion"); }


extern(D):
private:

extern(C) void phy_wakeup_reinit(ubyte is_wifi);

enum int ok = 0, failed = -1;

int queue_push(Queue** queue, void* message, uint timeout, bool front)
{
    version (StockFreeRTOS)
    {
        Operation use;
        auto object = use.pin(queue);
        return object && queue_write(object, message, wait_ms(timeout), !may_wait(), front) ? ok : failed;
    }
    else
    {
        if (!*queue || !queue_write(*queue, message, wait_ms(timeout), !may_wait(), front))
            return failed;
        wake_from_interrupt();
        return ok;
    }
}

version (StockFreeRTOS) {}
else
{
    // The vendor's interrupt handlers use the same calls as its tasks, often while a task is running.
    bool may_wait() => in_task() && !in_interrupt();

    bool in_interrupt()
    {
        uint exception;
        asm nothrow @nogc { "mrs %0, ipsr" : "=r" (exception); }
        return exception != 0;
    }

    // The next beacon is lost unless the MAC's task has it ready in time, so the main loop must not finish its sleep first.
    void wake_from_interrupt()
    {
        if (in_interrupt())
            signal();
    }
}

// Above the libraries' own threads, so expiries are delivered before the work they gate.
enum uint timer_priority = 16;

// adc_config_t
struct AdcSettings
{
    uint clock, sample_rate, filter, steady;
    ubyte mode, source, channel, saturation;    // the vendor's enums take a byte
}

struct VendorTimer
{
    TimerRequest request;
    extern(C) void function(void*, void*) nothrow @nogc callback;
    void* left, right;
    VendorTimer* next_due;
    uint period;
    bool repeats, active, due;
}

__gshared bool phy_ready, phy_restarted;
__gshared Task* timer_task;
__gshared VendorTimer* due_head;

int wait_ms(uint timeout)
{
    // Native ticks are unsigned milliseconds, with UINT_MAX reserved for forever.
    version (StockFreeRTOS) return cast(int)timeout;
    else return timeout > int.max ? -1 : cast(int)timeout;
}

auto usecs_of(uint us)
{
    import urt.time : usecs;
    return us.usecs;
}

size_t free_bytes()
{
    import urt.driver.baremetal.heap : PoolStats, query_pool_stats;
    PoolStats stats;
    query_pool_stats(0, stats);
    return stats.total - stats.used;
}

void power_on(uint domain)
{
    auto guard = irq_critical();
    sys_write(SysReg.power, sys_read(SysReg.power) & ~(1u << domain));
}

VendorTimer* create_timer(uint period, bool repeats, void* callback, void* left, void* right)
{
    if (!timer_task)
    {
        version (StockFreeRTOS)
        {
            import urt.internal.sys.freertos : vTaskSuspendAll, xTaskResumeAll;
            if (!may_wait())
                return null;
            vTaskSuspendAll();
            scope(exit) xTaskResumeAll();
            if (!timer_task)
                task_create(&bk7258_timer_task, "wifi_timer", 3072, null, timer_priority, &timer_task);
        }
        else timer_task = task_create(&bk7258_timer_task, "wifi_timer", 3072, null, timer_priority);
    }
    auto timer = timer_task ? alloc!VendorTimer() : null;
    if (timer)
    {
        timer.callback = cast(typeof(timer.callback))callback;
        timer.left = left;
        timer.right = right;
        timer.period = period;
        timer.repeats = repeats;
    }
    return timer;
}

int arm(VendorTimer* timer)
{
    if (!timer)
        return failed;
    auto guard = irq_critical();
    unlink_due(timer);
    immutable deadline = get_time().ticks + msecs(timer.period ? timer.period : 1).ticks;
    timer.active = oneshot_set(timer.request, deadline, &expired, timer);
    return timer.active ? ok : failed;
}

int stop(VendorTimer* timer)
{
    if (!timer)
        return failed;
    auto guard = irq_critical();
    unlink_due(timer);
    timer.active = false;
    timer_cancel(timer.request);
    return ok;
}

void delete_timer(VendorTimer* timer)
{
    if (!timer)
        return;
    stop(timer);
    free(timer);
}

// Called with interrupts masked. The previous expiry may already be waiting for the timer task.
void unlink_due(VendorTimer* timer)
{
    if (!timer.due)
        return;
    for (auto link = &due_head; *link; link = &(*link).next_due)
    {
        if (*link is timer)
        {
            *link = timer.next_due;
            timer.next_due = null;
            timer.due = false;
            return;
        }
    }
}

// Timer interrupt: hand the expiry to the timer task.
void expired(void* context)
{
    auto timer = cast(VendorTimer*)context;
    auto guard = irq_critical();
    if (timer.active && !timer.due)
    {
        timer.due = true;
        timer.next_due = due_head;
        due_head = timer;
    }
    version (StockFreeRTOS) notify_timer(timer_task);
    else signal();
}

VendorTimer* take_due()
{
    auto guard = irq_critical();
    auto timer = due_head;
    if (timer)
    {
        due_head = timer.next_due;
        timer.next_due = null;
        timer.due = false;
    }
    return timer;
}

extern(C) void bk7258_timer_task(void*)
{
    while (true)
    {
        version (StockFreeRTOS) wait_timer();
        else wait_for(-1, () => due_head !is null);
        while (true)
        {
            typeof(VendorTimer.callback) callback;
            void* left, right;
            {
                version (StockFreeRTOS) auto guard = irq_critical();
                auto timer = take_due();
                if (!timer)
                    break;
                if (!timer.active)
                    continue;
                if (timer.repeats)
                    arm(timer);
                else
                    timer.active = false;
                callback = timer.callback;
                left = timer.left;
                right = timer.right;
            }
            callback(left, right);
        }
    }
}

unittest
{
    auto guard = irq_critical();
    auto saved = due_head;
    due_head = null;
    scope(exit) due_head = saved;
    VendorTimer a, b;
    a.active = b.active = true;
    expired(&a);
    expired(&b);
    assert(stop(&a) == ok && arm(&a) == ok);
    assert(take_due() is &b && !take_due());
    expired(&a);
    assert(arm(&a) == ok && !take_due());
    expired(&a);
    assert(take_due() is &a && !take_due());
    stop(&a);
}
