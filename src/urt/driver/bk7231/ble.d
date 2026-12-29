/// BK7238 and BK7231N share the RF front end with Wi-Fi. Use the controller's H4
/// interface in memory and keep both physical UARTs on the uRT driver.
module urt.driver.bk7231.ble;

version (BekenBle):

import urt.driver.bk7231.h4;
import urt.driver.bk7231.wifi : prepare_controller, radio_idle, wifi_servicing_radio;
import urt.driver.ble;
import urt.driver.hci_host;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable, irq_line_disable;
import urt.time : get_time, MonoTime, msecs, seconds;

nothrow @nogc:

enum uint num_ble = 1;

mixin HciDriver!(opened, up);

// The vendor controller library has no initiator.
version (BK7231N)
    bool ble_hw_connect(uint port, ref const ubyte[6] peer, BLEAddrType type, ref const BLEConnConfig cfg)
        => false;

bool ble_hw_open(uint port, ref const BLEConfig cfg)
{
    if (port || opened || servicing)
        return false;
    {
        auto guard = irq_critical();
        auto previous = irq_handler_set(btdm, &interrupt);
        if (previous)
        {
            irq_handler_set(btdm, previous);
            return false;
        }
        previous = irq_handler_set(ble, &interrupt);
        if (previous)
        {
            irq_handler_set(ble, previous);
            irq_handler_set(btdm, null);
            return false;
        }
        import urt.driver.bk7231.radio_irq : controller_priorities;
        irq_line_disable(btdm);
        irq_line_disable(ble);
        controller_priorities();
    }
    failed = false;
    opened = true;
    reset.clear();
    open_transport(&signal);
    until = get_time();
    return true;
}

bool ble_hw_starting(uint port)
    => !port && opened && !ble_hw_failed(port) && !(up && host_ready);

bool ble_hw_failed(uint port)
    => !port && opened && (failed || transport_failed() || (up && host_failed));

bool ble_hw_stop(uint port)
{
    if (port || !opened)
        return true;
    {
        auto guard = irq_critical();
        irq_line_disable(btdm);
        irq_line_disable(ble);
        irq_handler_set(btdm, null);
        irq_handler_set(ble, null);
        opened = up = false;
    }
    host_stop();
    close_transport();
    if (started)
    {
        started = false;
        controller_stop();
    }
    return true;
}

void ble_hw_close(uint port)
{
    if (!port)
    {
        ble_hw_stop(port);
        ready = null;
    }
}

bool ble_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing || !budget || ble_hw_failed(port))
        return false;
    servicing = true;
    scope (exit) servicing = false;
    if (!started)
    {
        if (!prepare_controller() || !reserve_heaps())
        {
            failed = true;
            return false;
        }
        started = true;
        controller_start();
        if (!heaps_consumed())
        {
            release_heaps();
            failed = true;
            return false;
        }
        {
            auto guard = irq_critical();
            irq_line_enable(btdm);
            irq_line_enable(ble);
        }
        until = get_time() + 4.seconds;
    }
    if (!wifi_servicing_radio())
    {
        import urt.driver.bk7231.radio_timer : service_radio_timer;
        import urt.driver.vendor_tasks : service_tasks;
        service_radio_timer(get_time());
        service_tasks();
    }
    if (!up && get_time() >= until)
    {
        failed = true;
        return false;
    }
    rwip_schedule();
    while (budget && opened && !failed && service_transport(&receive_packet))
    {
        --budget;
        if (opened && !failed)
            rwip_schedule();
    }
    if (up)
    {
        // Scanning all the time would starve links and Wi-Fi. This interval drifts past every beacon.
        if (radio_idle && !host_has_links)
            host_scan_limit(0, 0);
        else
            host_scan_limit(130, 30);
        host_service();
        until = get_time() + 100.msecs;
    }
    return opened && !failed && !budget;
}

MonoTime ble_hw_service_deadline(uint port)
{
    if (port || !opened || ble_hw_failed(port))
        return MonoTime.init;
    // Hardware completion comes from FIQ. A slow check bounds stalled
    // commands even when the controller has stopped signalling.
    if (!wifi_servicing_radio())
    {
        import urt.driver.bk7231.radio_timer : radio_deadline;
        import urt.driver.vendor_tasks : next_task_deadline;
        auto next = radio_deadline();
        immutable task = next_task_deadline();
        if (task < until.ticks && (!next || task < next.ticks))
            return task ? MonoTime(task) : get_time();
        if (next && next < until)
            return next;
    }
    return until;
}

void ble_hw_poll(uint port)
{
    ble_hw_service(port, 32);
}

void ble_hw_set_ready_callback(BLEReadyCallback cb)
{
    ready = cb;
    if (opened)
        signal();
}

uint ble_hw_take_rx_drops(uint port)
    => host_take_rx_drops();

private:

enum uint btdm = 29, ble = 30;
__gshared BLEReadyCallback ready;
__gshared bool opened, up, failed, servicing, started;
__gshared MonoTime until;
__gshared HciReader reset;

extern(C)
{
    void rwip_schedule();
    void rwip_isr();
    void rwble_isr();
    void ble_set_power_up(uint on);
    void ble_clk_power_up(uint on);
    void ble_coex_set_pta(bool enable);
    void ble_switch_rf_to_wifi();
    void ble_sys_mode_init(ubyte mode);
    void rwip_dyn_heap_free();
    void rwip_init(uint reason);
    void* __real_os_zalloc(size_t bytes);
    void os_free(void* ptr);
    ubyte manual_cal_get_ble_pwr_idx(ubyte channel);
    void wifi_get_mac_address(char* mac, ubyte role);
    extern __gshared ubyte[6] common_default_bdaddr;
    version (BK7238)
        extern __gshared ubyte[0x1d68] ex_mem;
    extern __gshared ubyte tx_pwr_idx;
}

package void controller_wake() { signal(); }

void signal()
{
    if (opened && ready)
        ready();
}

void interrupt(uint line)
{
    if (line == btdm)
        rwip_isr();
    else
        rwble_isr();
    signal();
}

size_t receive_packet(const(ubyte)[] bytes)
{
    if (up)
        return host_receive(bytes);
    foreach (i, value; bytes)
    {
        if (!reset.put(value))
            continue;
        auto event = reset.packet;
        if (event.length == 7 && event[0] == 4 && event[1] == 14 && event[4] == 3 && event[5] == 12)
        {
            failed = event[6] != 0 || !event[3];
            if (!failed)
            {
                up = true;
                host_start(&send_packet, null, &forget_packets);
            }
            return i + 1;
        }
    }
    return bytes.length;
}

// The controller calls the application entry point after bringing up H4.
// The first HCI command selects the external host instead of the SDK app.
extern(C) void appm_init()
{
    static immutable ubyte[4] hci_reset = [1, 3, 12, 0];
    if (!send_packet(hci_reset[]))
        failed = true;
}

version (BK7238)
{
    // prf_add_profile returns unsupported for a null interface. GATT is
    // managed by the external host.
    extern(C) const(void)* bk_ble_prf_itf_get() => null;
}
else
{
    // The controller needs only these two symbols from the vendor host.
    // Defining them here keeps its GAP, GATT and L2CAP out of the image.
    extern(C) void rwble_hl_init(ubyte type) {}
    extern(C) ubyte gapc_get_conidx(ushort handle) => 0xff;
}

// Controller memory faults must reach the native reset recorder. The
// vendor reboot implementation assumes ownership of the watchdog.
extern(C) noreturn __wrap_platform_reset(uint error)
{
    import urt.driver.bk7231.reset : chip_reset;
    import urt.driver.reset : ResetMark, reset_record_mark;
    reset_record_mark(ResetMark.crashed);
    chip_reset();
}

extern(C) void __wrap_ble_send_msg(uint message)
{
    // The controller schedules work with BLE_MSG_POLL. DUT mode and
    // thread exit belong to the SDK application, which is never started.
    if (message == 0)
        signal();
}

// rwip_init in the pinned controller passes these four allocations directly
// to the kernel without checking for null. Reserve all four before power-up.
// Once claimed, each block belongs to rwip_dyn_heap_free.
version (BK7238)
    private enum size_t[4] heap_sizes = [4044, 3084, 8828, 668];
else
    private enum size_t[4] heap_sizes = [1576, 3084, 13940, 668];
private __gshared void*[heap_sizes.length] reserved;
private __gshared size_t next_heap;

bool reserve_heaps()
{
    foreach (i, size; heap_sizes)
    {
        reserved[i] = __real_os_zalloc(size);
        if (!reserved[i])
        {
            release_heaps();
            return false;
        }
    }
    next_heap = 0;
    return true;
}

bool heaps_consumed() => next_heap == reserved.length;

void release_heaps()
{
    foreach (ref ptr; reserved)
        if (ptr)
        {
            os_free(ptr);
            ptr = null;
        }
}

private __gshared bool initializing;

extern(C) void* __wrap_os_zalloc(size_t bytes)
{
    import urt.driver.bk7231.radio_irq : platform_is_in_interrupt_context;
    if (!initializing || platform_is_in_interrupt_context() ||
        heaps_consumed() || bytes != heap_sizes[next_heap])
        return __real_os_zalloc(bytes);
    auto ptr = reserved[next_heap];
    reserved[next_heap++] = null;
    return ptr;
}

void controller_start()
{
    ble_set_power_up(1);
    ble_clk_power_up(1);
    ble_sys_mode_init(0);
    ubyte[6] mac;
    wifi_get_mac_address(cast(char*)mac.ptr, 2);
    foreach (i; 0 .. mac.length)
        common_default_bdaddr[i] = mac[$ - 1 - i];
    version (BK7238)
        ex_mem[] = 0;
    initializing = true;
    rwip_init(0);
    initializing = false;
    tx_pwr_idx = manual_cal_get_ble_pwr_idx(19);
    ble_coex_set_pta(true);
}

void controller_stop()
{
    {
        auto guard = irq_critical();
        ble_set_power_up(0);
        ble_clk_power_up(0);
    }
    ble_switch_rf_to_wifi();
    rwip_dyn_heap_free();
}
