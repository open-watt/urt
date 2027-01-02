/// Bluetooth LE on the BK7258. The controller is Beken's library, and shares the radio with Wi-Fi, whose start
/// calibrates it.
module urt.driver.bk7258.ble;

import urt.driver.bk7258.wake : Radio, set_wake, wake_radios;
import urt.driver.bk7258.wifi : radio_failed, radio_idle, radio_started, start_radio;
import urt.driver.bk7258.wlan_link : Frames;
import urt.driver.bk7258.wpan : bluetooth_stopped, wpan_active;
import urt.driver.ble;
import urt.driver.hci_host;
import urt.driver.vendor_tasks : service_tasks, task_create, tasks_due, wait_for;
import urt.log : log_error, log_info;
import urt.mem : memcpy;
import urt.mem.pagepool : Page, page_alloc, page_free, page_free_generation, page_wait, PageWaiter;
import urt.time : MonoTime;

nothrow @nogc:

enum uint num_ble = 1;

bool ble_hw_open(uint port, ref const BLEConfig cfg)
{
    if (port || opened || !start_radio())
        return false;
    // A task still turning the controller off carries on by turning it on again.
    if (!running && !task_create(&bk7258_ble_task, "ble", 4096, null, 2))
        return false;
    running = true;
    opened = true;
    ++session;
    signal();
    return true;
}

bool ble_hw_starting(uint port)
    => !port && opened && !ble_hw_failed(port) && !(up && host_ready);

bool ble_hw_failed(uint port)
    => !port && opened && (failed || (up && host_failed));

bool ble_hw_stop(uint port)
{
    if (port || !opened)
        return true;
    if (!stopping)
        host_stop();
    stopping = true;
    up = false;
    signal();
    return !running;
}

void ble_hw_close(uint port)
{
    if (port || !opened)
        return;
    ble_hw_stop(port);
    opened = stopping = failed = false;
    // Tasks that this radio was running are now up to the others.
    wake_radios();
}

bool ble_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    servicing = true;
    scope(exit) servicing = false;
    // What one task did may be what another waits for, and the controller's own task waits for what happens here.
    bool again = service_tasks();
    const links = host_has_links;
    for (; up && budget && received.first; --budget)
    {
        again = true;
        // Detach before the host's callbacks, which can close the controller.
        auto page = received.pop();
        scope(exit) page_free(page);
        for (auto data = cast(const(ubyte)[])page.data; up && data.length; )
            data = data[host_receive(data) .. $];
    }
    if (up)
        host_service();
    return opened && (again || received.first || links != host_has_links);
}

MonoTime ble_hw_service_deadline(uint port)
{
    if (port || !opened)
        return MonoTime.init;
    const tasks = tasks_due(), host = up ? host_deadline() : MonoTime.init;
    return !tasks || (host && host < tasks) ? host : tasks;
}

void ble_hw_poll(uint port)
{
    if (ble_hw_service(port, 32))
        signal();
}

mixin HciDriver!(opened, up);

void ble_hw_set_ready_callback(BLEReadyCallback cb)
{
    ready = cb;
    set_wake(Radio.bluetooth, cb);
    if (opened)
        signal();
}

uint ble_hw_take_rx_drops(uint port)
{
    const n = lost;
    lost = 0;
    return n + host_take_rx_drops();
}


package:

/// Asks the main loop to call ble_hw_service soon. Usable in an interrupt.
void signal()
{
    if (ready)
        ready();
}


private:

enum uint max_received = 48;

__gshared BLEReadyCallback ready;
__gshared bool opened, up, running, stopping, failed, servicing, refused;
__gshared uint session, lost;
__gshared Frames received, sending;     // HCI packets, each starting with its type
__gshared PageWaiter page_waiter;

extern(C) int bk7258_ble_start();
extern(C) int bk7258_ble_stop();
extern(C) int bk_ble_hci_raw_to_controller(const(ubyte)* packet, ushort length);

/// Whether the user still wants what the task started for `mine`.
bool wanted(uint mine)
    => opened && !stopping && session == mine;

bool has_radio_alone()
    => radio_idle && !wpan_active && !host_has_links;

/// The controller's calls may wait, so its packets go out from the task. The host offers a refused one again in the
/// next pass, which is asked for once there is room.
bool send(const(ubyte)[] packet)
{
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
    while (opened && !stopping && !failed)
    {
        const mine = session;
        wait_for(-1, () => !wanted(mine) || radio_started || radio_failed);
        const started = wanted(mine) && !radio_failed && bk7258_ble_start() == 0;
        if (wanted(mine) && !started)
        {
            log_error("ble", radio_failed ? "the radio, which the controller needs, did not start" : "controller did not start");
            failed = true;
        }
        else if (wanted(mine))
        {
            log_info("ble", "controller started");
            up = true;
            host_start(&send, null, &forget, &signal);
            while (wanted(mine) && !host_failed)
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
                // Scanning all the time would starve links and Wi-Fi. This interval drifts past every beacon.
                const alone = has_radio_alone();
                if (alone)
                    host_scan_limit(0, 0);
                else
                    host_scan_limit(130, 30);
                wait_for(-1, () => !wanted(mine) || host_failed || (!received.first && sending.first) ||
                    has_radio_alone() != alone);
            }
            failed = wanted(mine);
        }
        up = false;
        if (started)
        {
            bk7258_ble_stop();
            bluetooth_stopped();
        }
        received.clear();
        sending.clear();
    }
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
