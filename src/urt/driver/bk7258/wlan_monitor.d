/// Raw 802.11 capture, alone on a channel or beside the station and the access point.
module urt.driver.bk7258.wlan_monitor;

import urt.driver.bk7258.wifi : scan_busy, signal;
import urt.driver.bk7258.wlan_ap : ap_busy;
import urt.driver.bk7258.wlan_link : Frames, mac_address;
import urt.driver.bk7258.wlan_sta : sta_busy;
import urt.driver.bk7258.wpan : wifi_uses_radio;
import urt.driver.vendor_tasks : task_create, task_sleep, wait_for;
import urt.driver.wifi;
import urt.log;
import urt.mem : memcpy;
import urt.mem.pagepool : page_alloc, page_free;

nothrow @nogc:
package:

void monitor_set(WifiRawRxCallback callback)
{
    receiver = callback;
    if (!callback)
        captured.clear();
}

/// Applies while no network holds the radio.
void monitor_tune(ubyte channel)
{
    wanted = channel;
}

/// Follows the requested state. Call from the service loop once the radio has started.
void monitor_service()
{
    if (receiver && !active && task_create(&bk7258_monitor_task, "wlan-mon", 4096, null, 1))
        active = true;
}

/// The task still has work after the radio closes.
bool monitor_busy()
    => active;

/// The channel the monitor chose, 0 while a network does.
ubyte monitor_channel()
    => tuned;

/// Waits until the monitor has left the channel to the networks. The MAC only lets it choose while it is alone.
void await_monitor()
{
    wait_for(-1, () => !holding);
}

bool deliver_raw(ref size_t budget)
{
    while (captured.first && budget)
    {
        --budget;
        // Detach before the callback, which can stop the capture.
        auto page = captured.pop();
        scope(exit) page_free(page);
        const frame = cast(const(ubyte)[])page.data;
        receiver(Wifi(0), frame[info_bytes .. $], cast(byte)frame[0], frame[1]);
    }
    return captured.first !is null;
}

uint take_raw_drops()
{
    const n = drops;
    drops = 0;
    return n;
}


private:

enum uint max_captured = 16;
enum size_t max_raw_frame = 2346, info_bytes = 2;

/// The start of the vendor's rx_payloaddesc.
struct Payload
{
    uint pattern;
    const(Payload)* next;
    const(ubyte)* first, last;
}

__gshared WifiRawRxCallback receiver;
__gshared Frames captured;
__gshared uint drops;
__gshared ubyte wanted, tuned;
__gshared bool active, holding, listening;

extern(C) int bk7258_wlan_tap(bool on);
extern(C) int bk7258_wlan_tune(const(ubyte)* mac, ubyte channel);
extern(C) int bk7258_wlan_untune();

/// The channel to hold now, 0 while the networks have the radio.
ubyte free_channel()
    => !receiver || ap_busy() || sta_busy() || scan_busy() ? 0 : wanted;

/// Whether the state is not yet the requested one.
bool unfinished()
{
    const channel = free_channel();
    return !receiver || !listening || (holding ? !tuned || tuned != channel : channel != 0);
}


extern(C):

void bk7258_monitor_task(void*)
{
    enum int retry_ms = 100;
    bool failing;
    listening = false;
    wifi_uses_radio(true);
    while (true)
    {
        if (!unfinished())
        {
            failing = false;
            wait_for(-1, () => unfinished());
        }
        const channel = free_channel();
        int result;
        if (holding && (!tuned || tuned != channel))
        {
            tuned = 0;
            result = bk7258_wlan_untune();
            holding = result != 0;
        }
        else if (receiver && !listening)
        {
            result = bk7258_wlan_tap(true);
            listening = !result;
        }
        else if (channel && !holding)
        {
            // Even a failed attempt may leave an interface to remove.
            holding = true;
            const mac = mac_address(WifiVif.sta);
            result = bk7258_wlan_tune(mac.ptr, channel);
            if (!result)
                tuned = channel;
        }
        else
        {
            listening = false;
            result = bk7258_wlan_tap(false);
            if (!result && !receiver)
                break;
        }
        if (!result)
            continue;
        if (!failing)
            log_error("wlan", "monitor is retrying after error ", result);
        failing = true;
        task_sleep(retry_ms);
    }
    wifi_uses_radio(false);
    active = false;
}

/// The MAC's thread lends each frame it accepts.
void bk7258_wlan_captured(const(Payload)* payload, uint length, byte rssi, ubyte channel)
{
    if (!receiver)
        return;
    auto page = length && length <= max_raw_frame && captured.used < max_captured ? page_alloc(length + info_bytes) : null;
    if (!page)
    {
        ++drops;
        return;
    }
    auto to = cast(ubyte[])page.data;
    to[0] = rssi;
    to[1] = channel;
    for (to = to[info_bytes .. $]; to.length && payload; payload = payload.next)
    {
        const size_t held = payload.last + 1 - payload.first, used = held < to.length ? held : to.length;
        memcpy(to.ptr, payload.first, used);
        to = to[used .. $];
    }
    if (to.length)
    {
        ++drops;
        page_free(page);
        return;
    }
    captured.append(page);
    if (captured.used == 1)
        signal();
}

unittest
{
    static void take(Wifi, const(ubyte)[] frame, byte rssi, ubyte channel) nothrow @nogc
    {
        assert(frame == cast(const(ubyte)[])"abcde" && rssi == -40 && channel == 6);
        monitor_set(null);
    }
    static immutable ubyte[8] data = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'];
    Payload second = {first: data.ptr + 3, last: data.ptr + 7}, first = {next: &second, first: data.ptr, last: data.ptr + 2};
    receiver = &take;
    bk7258_wlan_captured(&first, 5, -40, 6);
    bk7258_wlan_captured(&first, 9, -40, 6);
    assert(captured.used == 1 && take_raw_drops() == 1 && !take_raw_drops());
    size_t budget = 1;
    assert(!deliver_raw(budget) && !budget && !receiver);
}
