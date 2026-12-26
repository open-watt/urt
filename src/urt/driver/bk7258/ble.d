/// Bluetooth LE on the BK7258. The controller is Beken's library, and shares the radio with Wi-Fi, whose start
/// calibrates it.
module urt.driver.bk7258.ble;

version (BK7258Wlan):

import urt.driver.bk7258.wifi : radio_failed, radio_idle, radio_started, start_radio;
import urt.driver.bk7258.wlan_link : Frames;
import urt.driver.bk7258.wpan : bluetooth_stopped, wpan_active;
import urt.driver.ble;
import urt.driver.hci_host;
import urt.driver.vendor_tasks : service_tasks, task_create, task_sleep;
import urt.log : log_error, log_info;
import urt.mem : memcpy;
import urt.mem.pagepool : page_alloc, page_free;
import urt.time : get_time, MonoTime, msecs;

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
    return !running;
}

void ble_hw_close(uint port)
{
    if (port || !opened)
        return;
    ble_hw_stop(port);
    opened = stopping = failed = false;
}

bool ble_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    servicing = true;
    scope(exit) servicing = false;
    service_tasks();
    for (; up && budget && received.first; --budget)
    {
        // Detach before the host's callbacks, which can close the controller.
        auto page = received.pop();
        scope(exit) page_free(page);
        for (auto data = cast(const(ubyte)[])page.data; up && data.length; )
            data = data[host_receive(data) .. $];
    }
    if (up)
        host_service();
    return up && received.first;
}

// The vendor's tasks also need polling while they wait on timers or interrupts.
MonoTime ble_hw_service_deadline(uint port)
    => opened ? get_time() + 2.msecs : MonoTime.init;

void ble_hw_poll(uint port)
{
    ble_hw_service(port, 32);
}

bool ble_hw_scan_start(uint port, ref const BLEScanConfig cfg)
{
    if (opened)
        host_scan_start(cfg);
    return opened;
}

void ble_hw_scan_stop(uint port)
{
    host_scan_stop();
}

BLEAdv ble_hw_adv_start(uint port, ref const BLEAdvConfig cfg)
{
    return opened && host_adv_start(cfg) ? BLEAdv(0) : BLEAdv.init;
}

void ble_hw_adv_stop(uint port, BLEAdv)
{
    host_adv_stop();
}

bool ble_hw_connect(uint port, ref const ubyte[6] peer, BLEAddrType type, ref const BLEConnConfig cfg)
    => up && host_connect(peer, type, cfg);
void ble_hw_connect_cancel(uint port)
{
    if (up)
        host_connect_cancel();
}
bool ble_hw_disconnect(uint port, BLEConn conn)
    => up && host_disconnect(conn);
bool ble_hw_gatt_discover(uint port, BLEConn conn)
    => up && host_discover(conn);
bool ble_hw_gatt_read(uint port, BLEConn conn, ushort handle)
    => up && host_read(conn, handle);
bool ble_hw_gatt_write(uint port, BLEConn conn, ushort handle, const(ubyte)[] data, bool with_response)
    => up && host_write(conn, handle, data, with_response);
bool ble_hw_gatt_subscribe(uint port, BLEConn conn, ushort handle, bool enable)
    => up && host_subscribe(conn, handle, enable);
ushort ble_hw_get_mtu(uint port, BLEConn conn)
    => up ? host_mtu(conn) : 0;
byte ble_hw_get_rssi(uint port, BLEConn conn)
    => up ? host_rssi(conn) : -128;

bool ble_hw_get_mac(uint port, ref ubyte[6] mac)
{
    if (!up || !host_ready)
        return false;
    mac = host_address;
    return true;
}

void ble_hw_set_scan_callback(uint port, BLEScanCallback cb)
{
    host_callbacks.scan = cb;
}

void ble_hw_set_conn_callback(uint port, BLEConnCallback cb)
{
    host_callbacks.conn = cb;
}

void ble_hw_set_discover_callback(uint port, BLEDiscoverCallback cb)
{
    host_callbacks.discover = cb;
}

void ble_hw_set_read_callback(uint port, BLEReadCallback cb)
{
    host_callbacks.read = cb;
}

void ble_hw_set_write_callback(uint port, BLEWriteCallback cb)
{
    host_callbacks.write = cb;
}

void ble_hw_set_notify_callback(uint port, BLENotifyCallback cb)
{
    host_callbacks.notify = cb;
}

void ble_hw_set_ready_callback(BLEReadyCallback cb)
{
    ready = cb;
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
__gshared bool opened, up, running, stopping, failed, servicing;
__gshared uint session, lost;
__gshared Frames received, sending;     // HCI packets, each starting with its type

extern(C) int bk7258_ble_start();
extern(C) int bk7258_ble_stop();
extern(C) int bk_ble_hci_raw_to_controller(const(ubyte)* packet, ushort length);

/// Whether the user still wants what the task started for `mine`.
bool wanted(uint mine)
    => opened && !stopping && session == mine;

/// The controller's calls may wait, so its packets go out from the task.
bool send(const(ubyte)[] packet)
{
    if (sending.used == Frames.limit)
        return false;
    auto page = page_alloc(packet.length);
    if (!page)
        return false;
    memcpy(cast(void*)page.data.ptr, packet.ptr, packet.length);
    return sending.push(page);
}

extern(C) void bk7258_ble_task(void*)
{
    while (opened && !stopping && !failed)
    {
        const mine = session;
        while (wanted(mine) && !radio_started && !radio_failed)
            task_sleep(1);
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
            host_start(&send);
            while (wanted(mine) && !host_failed)
            {
                while (auto page = sending.pop())
                {
                    bk_ble_hci_raw_to_controller(cast(const(ubyte)*)page.data.ptr, cast(ushort)page.length);
                    page_free(page);
                }
                // Scanning all the time would starve links and Wi-Fi. This interval drifts past every beacon.
                if (radio_idle && !wpan_active && !host_has_links)
                    host_scan_limit(0, 0);
                else
                    host_scan_limit(130, 30);
                task_sleep(1);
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
