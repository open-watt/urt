/// Raw 802.11 capture and transmission on wlan0, alone or beside the station and access point.
module urt.driver.ameba.wlan_monitor;

version (AmebaD):

import core.volatile;
import urt.driver.ameba.wlan_control : rtw_hal_set_hwreg;
import urt.driver.ameba.wlan_power : hold_radio, RadioUser, release_radio;
import urt.driver.ameba.wlan_wpa : adapter;
import urt.driver.vendor_tasks : task_create, task_sleep, wait_for;
import urt.driver.wifi : Wifi, WifiRawRxCallback;
import urt.log : log_warning;
import urt.mem.alloc : alloc, free;

nothrow @nogc:
package:

/// Frames go to `callback` from `deliver_raw`. Null stops the capture.
void monitor_set(WifiRawRxCallback callback)
{
    receiver = callback;
    if (!callback)
        while (used)
            free(pop().data);
}

/// Applies whenever neither the station nor the access point holds the radio.
void monitor_tune(ubyte channel)
{
    wanted_channel = channel;
}

/// Follows the requested state. Call from the service loop once the radio has started.
void monitor_service(bool radio_free)
{
    tunable = radio_free;
    if (receiver && !active && task_create(&run_monitor, "wlan-mon", 4096, null, 6))
        active = true;
}

/// The fibre still has work after the radio closes.
bool monitor_busy()
    => active;

/// The channel the radio is on, 0 when unknown.
ubyte radio_channel()
{
    auto a = adapter(0);
    return a ? (*cast(ubyte**)(a + shared_device))[operating_channel] : 0;
}

/// Returns true while frames remain.
bool deliver_raw(ref size_t budget)
{
    while (used && budget)
    {
        --budget;
        auto item = pop();
        scope(exit) free(item.data);
        receiver(Wifi(0), item.data, item.rssi, item.channel);
    }
    return used != 0;
}

uint take_raw_drops()
{
    const n = drops;
    drops = 0;
    return n;
}

/// Sends a complete frame, without FCS, at the basic rate.
bool raw_tx(const(ubyte)[] frame)
{
    auto a = adapter(0);
    if (!a || frame.length < 10 || frame.length > 1536)
        return false;
    auto x = alloc_mgtxmitframe(a + transmit_state);
    if (!x)
        return false;
    update_mgntframe_attrib(a, x + frame_attributes);
    auto buffer = *cast(ubyte**)(x + frame_buffer);
    buffer[0 .. descriptor] = 0;
    buffer[descriptor .. descriptor + frame.length] = frame[];
    *cast(uint*)(x + frame_length) = cast(uint)frame.length;
    *cast(uint*)(x + frame_last_length) = cast(uint)frame.length;
    return dump_mgntframe(a, x) >= 0;
}

private:

struct Item
{
    ubyte[] data;
    byte rssi;
    ubyte channel;
}
__gshared WifiRawRxCallback receiver;
__gshared Item[16] items;
__gshared uint first, used, drops;
__gshared ubyte wanted_channel;
__gshared bool active, tunable;

Item pop()
{
    auto item = items[first];
    first = (first + 1) % items.length;
    --used;
    return item;
}

// Offsets into the pinned driver's structures, read from its own rtw_promisc.o and issue_deauth.
enum uint shared_device = 8, operating_channel = 8, bandwidth = 0x522, own_address = 0x1cb9, transmit_state = 0xa80,
    receive_state = 0xcac, capturing = 0xf80, driver_filter = 0xf90;
enum uint frame_attributes = 8, frame_length = 0x14, frame_last_length = 0x18, frame_buffer = 0x80, descriptor = 0x28;
enum uint received_rssi = 0x89, received_length = 0xa0, received_data = 0xa8;
enum uint all_frames = 3; // every 802.11 frame the radio decodes

// The radio's receive filter, and which types of data frame it passes.
enum uint receive_filter = 0x4008_0608, data_filter = 0x4008_06a4;
enum uint any_address = 1, own_network_only = 0xc0;

/// The driver sets its own filter when it scans, joins, leaves or starts an access point.
bool filter_passes_all()
    => (volatileLoad(cast(uint*)receive_filter) & (any_address | own_network_only)) == any_address &&
        volatileLoad(cast(ushort*)data_filter) == 0xffff;

bool on_channel()
    => !tunable || !wanted_channel || radio_channel == wanted_channel;

void keep_capturing(ubyte* a)
{
    enum ubyte capture_filter = 0x55;
    ubyte mode = all_frames;
    rtw_hal_set_hwreg(a, capture_filter, &mode);
    // This saved the driver's filter, to restore after the capture, but perhaps with our bit still in it.
    *cast(uint*)(a + driver_filter) &= ~any_address;
}

extern(C) void run_monitor(void*)
{
    enum int wake_retry_ms = 1000, retry_ms = 100;
    auto a = adapter(0);
    bool held, warned;
    while (receiver && a)
    {
        held = hold_radio(RadioUser.capture);
        if (held)
            break;
        if (!warned)
            log_warning("wifi", "the radio did not wake for monitor mode, retrying");
        warned = true;
        task_sleep(wake_retry_ms);
    }
    // The capture may have been cancelled while the radio woke.
    if (held && receiver)
    {
        // The driver assumes a 40 MHz capture when it is built for one, and never restores the setting.
        const ushort width = *cast(ushort*)(a + bandwidth);
        _promisc_set(all_frames, null, 0);
        *cast(ushort*)(a + bandwidth) = width;
        // The driver hands frames for the access point to its second interface.
        if (auto b = adapter(1))
            b[capturing] = 1;
        while (receiver)
        {
            if (!filter_passes_all)
                keep_capturing(a);
            if (!on_channel)
                set_channel_bwmode(a, wanted_channel, 0, 0);
            // The driver has just refused if either is still wrong.
            if (!filter_passes_all || !on_channel)
                task_sleep(retry_ms);
            else
                wait_for(-1, () => !receiver || !filter_passes_all || !on_channel);
        }
        if (auto b = adapter(1))
            b[capturing] = 0;
        _promisc_set(0, null, 0);
    }
    if (held)
        release_radio(RadioUser.capture);
    active = false;
}

extern(C):

/// The driver calls this for every frame while capturing. Three asks it to process the frame as
/// usual; otherwise the frame is ours to release.
int promisc_recv_func(ubyte* a, ubyte* frame)
{
    const length = *cast(uint*)(frame + received_length);
    auto data = *cast(ubyte**)(frame + received_data);
    // The second interface gets its own copy of each multicast frame.
    const repeat = a == adapter(1) && length >= 10 && (data[4] & 1);
    if (receiver && !repeat && length >= 10 && length <= 2400)
    {
        ubyte[] copy = used < items.length ? cast(ubyte[])alloc(length, 4) : null;
        if (copy.ptr)
        {
            copy[] = data[0 .. length];
            items[(first + used++) % items.length] =
                Item(copy, *cast(byte*)(frame + received_rssi), radio_channel);
        }
        else
            ++drops;
    }
    // Frames for other stations must not reach the driver's own protocol code.
    if (length >= 10 && ((data[4] & 1) || data[4 .. 10] == a[own_address .. own_address + 6] ||
        (adapter(1) && data[4 .. 10] == adapter(1)[own_address .. own_address + 6])))
        return 3;
    rtw_free_recvframe(frame, a + receive_state);
    return 0;
}

void promisc_deinit(ubyte* a)
{
    a[capturing] = 0;
    a[capturing + 1] = 0;
}

int _promisc_set(uint mode, void* callback, ubyte len_used);
void set_channel_bwmode(ubyte* a, ubyte channel, ubyte offset, ushort width);
int rtw_free_recvframe(ubyte* frame, void* queue);
ubyte* alloc_mgtxmitframe(void* transmit);
void update_mgntframe_attrib(ubyte* a, void* attributes);
int dump_mgntframe(ubyte* a, ubyte* frame);
