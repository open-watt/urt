/// Bluetooth LE on the BK7258. The controller is Beken's library, and shares the radio with Wi-Fi, whose start
/// calibrates it.
module urt.driver.bk7258.ble;

import urt.driver.bk7258.wake : Radio, set_wake, wake_radios;
import urt.driver.bk7258.wifi : radio_failed, radio_idle, radio_started, start_radio;
import urt.driver.bk7258.wlan_link : Frames;
import urt.driver.bk7258.wpan : bluetooth_stopped, wpan_active;
import urt.driver.ble_hci;
import urt.driver.vendor_tasks : service_tasks, task_create, tasks_due, wait_for;
import urt.log : log_error, log_info;
import urt.mem : memcpy;
import urt.mem.pagepool : Page, page_alloc, page_free, page_free_generation, page_wait, PageWaiter;
import urt.time : MonoTime;

nothrow @nogc:

enum uint num_ble_hci = 1;
enum uint ble_hci_links = 4;

bool ble_hci_open(uint port, HciReady ready_)
{
    if (port || opened || !start_radio() || !task_create(&bk7258_ble_task, "ble", 4096, null, 2))
        return false;
    ready = ready_;
    set_wake(Radio.bluetooth, ready);
    running = opened = true;
    signal();
    return true;
}

bool ble_hci_close(uint port)
{
    if (port || !opened)
        return true;
    if (!stopping)
    {
        stopping = true;
        up = false;
        signal();
    }
    if (running)
        return false;
    ready = null;
    set_wake(Radio.bluetooth, null);
    opened = stopping = failed = false;
    // Tasks that this radio was running are now up to the others.
    wake_radios();
    return true;
}

HciState ble_hci_state(uint port)
    => failed ? HciState.failed : up ? HciState.running : HciState.starting;

bool ble_hci_service(uint port, scope HciReceive receive)
{
    if (port || !opened)
        return false;
    // What one task did may be what another waits for, and the controller's own task waits for what happens here.
    bool again = service_tasks();
    for (uint budget = hci_batch; up && budget && received.first; --budget)
    {
        again = true;
        auto page = received.pop();
        const packet = cast(const(ubyte)[])page.data;
        const handle = closed_link(packet);
        if (handle != ushort.max)
            forget(handle);
        receive(packet);
        page_free(page);
    }
    return again;
}

MonoTime ble_hci_deadline(uint port)
    => opened ? tasks_due() : MonoTime.init;

/// The controller's calls may wait, so its packets go out from the task.
/// It asks for a pass once there is room for a refused one.
bool ble_hci_send(uint port, const(ubyte)[] packet)
{
    if (!up)
        return false;
    if (sending.used == Frames.limit)
    {
        refused = true;
        return false;
    }
    Page* page;
    while (true)
    {
        const generation = page_free_generation();
        page = page_alloc(packet.length);
        if (page)
            break;
        page_waiter.wake = () { signal(); };
        if (page_wait(&page_waiter, generation))
            return false;
    }
    memcpy(cast(void*)page.data.ptr, packet.ptr, packet.length);
    sending.append(page);
    signal();
    return true;
}

/// Scanning all the time would starve links and Wi-Fi. The longer interval drifts past every beacon.
HciScanTime ble_hci_scan_time(uint port, bool links_open)
    => links_open || !has_radio_alone ? HciScanTime(130, 30) : HciScanTime.init;

uint ble_hci_take_drops(uint port)
{
    const n = lost;
    lost = 0;
    return n;
}


package:

/// Asks the main loop to call ble_hci_service soon. Usable in an interrupt.
void signal()
{
    if (ready)
        ready();
}


private:

enum uint max_received = 48;

__gshared HciReady ready;
__gshared bool opened, up, running, stopping, failed, refused;
__gshared uint lost;
__gshared Frames received, sending;     // HCI packets, each starting with its type
__gshared PageWaiter page_waiter;

extern(C) int bk7258_ble_start();
extern(C) int bk7258_ble_stop();
extern(C) int bk_ble_hci_raw_to_controller(const(ubyte)* packet, ushort length);

bool wanted()
    => opened && !stopping;

bool has_radio_alone()
    => radio_idle && !wpan_active;

void forget(ushort handle)
{
    foreach (_; 0 .. sending.used)
    {
        auto page = sending.pop();
        if (is_acl_for(cast(const(ubyte)[])page.data, handle))
            page_free(page);
        else
            sending.append(page);
    }
}

extern(C) void bk7258_ble_task(void*)
{
    wait_for(-1, () => !wanted || radio_started || radio_failed);
    const started = wanted && !radio_failed && bk7258_ble_start() == 0;
    if (wanted && !started)
    {
        log_error("ble", radio_failed ? "the radio, which the controller needs, did not start" : "controller did not start");
        failed = true;
    }
    else if (wanted)
    {
        log_info("ble", "controller started");
        up = true;
        signal();
        bool alone = has_radio_alone;
        while (wanted)
        {
            // Unread input may end the connection that a queued packet is for, and give its handle to another.
            while (!received.first)
            {
                auto page = sending.pop();
                if (!page)
                    break;
                bk_ble_hci_raw_to_controller(cast(const(ubyte)*)page.data.ptr, cast(ushort)page.length);
                page_free(page);
            }
            if (refused && sending.used < Frames.limit)
            {
                refused = false;
                signal();
            }
            if (alone != has_radio_alone)
            {
                alone = !alone;
                signal(); // the scan time depends on it
            }
            wait_for(-1, () => !wanted || (!received.first && sending.first) || has_radio_alone != alone);
        }
    }
    up = false;
    if (started)
    {
        bk7258_ble_stop();
        bluetooth_stopped();
    }
    received.clear();
    sending.clear();
    running = false;
    signal();
}

extern(C) int bk7258_ble_received(const(ubyte)* packet, ushort length)
{
    if (!up)
        return 0;
    auto page = received.used < max_received ? page_alloc(length) : null;
    if (!page)
    {
        ++lost;
        return 0;
    }
    memcpy(cast(void*)page.data.ptr, packet, length);
    received.append(page);
    if (received.used == 1)
        signal();
    return 0;
}
