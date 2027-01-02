/// Control requests to the Realtek driver, laid out as in the SDK's wireless.h.
module urt.driver.ameba.wlan_control;

version (AmebaD)
    version = Control;
else version (unittest)
    version = Control;

version (Control):

import core.volatile : volatileStore;
import urt.driver.vendor_tasks : wait_for;
import urt.driver.wifi : WifiBand;
import urt.time : get_time, msecs;

version (AmebaD)
    import urt.driver.ameba.wlan_wpa : adapter;
else
    public import urt.driver.ameba.wlan_model : adapter, now_ms;

nothrow @nogc:
package:

enum Command : uint
{
    set_freq = 0x8b04,
    get_freq = 0x8b05,
    set_mode = 0x8b06,
    get_mode = 0x8b07,
    set_bssid = 0x8b14,
    get_bssid = 0x8b15,
    set_ssid = 0x8b1a,
    get_ssid = 0x8b1b,
    set_auth = 0x8b32,
    set_encoding = 0x8b34,
    get_encoding = 0x8b35,
    set_ap_ssid = 0x8bfe,
}

enum uint mode_auto = 0, mode_station = 2, mode_master = 3;
enum ushort alg_none = 0, alg_ccmp = 3;

struct Request
{
    char[16] device = 0;
    union
    {
        uint mode;
        ubyte[16] bytes;
        Point point;
    }
    struct Point
    {
        void* data;
        ushort size, flags;
    }
}
static assert(Request.sizeof == 32 && Request.mode.offsetof == 16);

/// rtw_encode_ext, with the 16 bytes that a readback reserves.
struct Encoding
{
    uint flags;
    ubyte[16] sequences;
    ushort family;
    ubyte[14] addr;
    ushort algorithm, key_length;
    ubyte[16] reserved;
}
static assert(Encoding.algorithm.offsetof == 36 && Encoding.sizeof == 56);

/// Interface 0 is the station and 1 the access point.
bool control(int index, Command command, ref Request request)
{
    request.device[0 .. 5] = "wlan0";
    request.device[4] = cast(char)('0' + index);
    return rltk_wlan_control(command, &request) >= 0;
}

/// Selects open system authentication, and CCMP or no encryption for the next network.
bool set_cipher(int index, bool secured)
{
    Request r;
    if (secured)
    {
        r.point = Request.Point(cast(void*)1, 0, 6); // RTW_AUTH_ALG_OPEN_SYSTEM, RTW_AUTH_80211_AUTH_ALG
        if (!control(index, Command.set_auth, r))
            return false;
        r = Request.init;
    }
    Encoding enc;
    enc.flags = 4; // RTW_ENCODE_EXT_GROUP_KEY
    enc.family = 1;
    enc.addr[0 .. 6] = 0xff;
    enc.algorithm = secured ? alg_ccmp : alg_none;
    r.point = Request.Point(&enc, 40, 0x401); // temporary, index one
    return control(index, Command.set_encoding, r);
}

/// The channel the interface operates on, 0 if unknown.
ubyte current_channel(int index)
{
    Request r;
    return control(index, Command.get_freq, r) ? r.bytes[6] : 0; // rtw_freq.i
}

bool is_network(int index, const(char)[] name, const(ubyte)[6] bssid)
{
    Request r;
    if (!control(index, Command.get_bssid, r) || r.bytes[2 .. 8] != bssid[])
        return false;
    char[33] actual = 0;
    r = Request.init;
    r.point = Request.Point(actual.ptr, 32, 0);
    return control(index, Command.get_ssid, r) && r.point.size == name.length && r.point.flags == 1 &&
        actual[0 .. name.length] == name[];
}

void wipe(char[] secret)
{
    foreach (ref c; cast(ubyte[])secret)
        volatileStore(&c, ubyte(0));
}

/// Checks a network name and its password, which is empty for an open network. A password of 64
/// hexadecimal digits would be a raw key, which is not supported.
bool acceptable(const(char)[] ssid, const(char)[] password)
{
    if (!ssid.length || ssid.length > 32 || (password.length && (password.length < 8 || password.length > 63)))
        return false;
    foreach (c; ssid)
        if (!c)
            return false;
    foreach (c; password)
        if (c < ' ' || c > '~')
            return false;
    return true;
}

/// What the driver's station is doing, as `StationState` flags.
uint station_state()
{
    enum uint fw_state = 0x10; // offset into the pinned driver's adapter, read from its own rtw_ioctl
    auto a = adapter(0);
    return a ? *cast(uint*)(a + fw_state) & (StationState.linked | StationState.linking | StationState.scanning) : 0;
}

/// Whether the radio is set up as an access point, which follows some time after a change of mode.
bool ap_applied()
{
    enum uint link_state = 0x624, link_role = 3; // role 3 is an access point
    auto a = adapter(1);
    return a && (*cast(uint*)(a + link_state) & link_role) == link_role;
}

/// Whether the driver still runs its access point.
bool ap_active()
{
    enum uint fw_state = 0x10, fw_ap = 0x10;
    auto a = adapter(1);
    return a && ((*cast(uint*)(a + fw_state) & fw_ap) || ap_applied());
}

/// Changing the access point's mode or starting its network also tells the radio's firmware that the station
/// has left, and it then ignores the station's traffic. Reports the station as joined again, as the driver
/// does after a join.
void restore_station()
{
    enum ubyte media_status = 0x48;
    if (!(station_state() & StationState.linked))
        return;
    ushort joined = 1; // The high byte is the station's number, 0.
    rtw_hal_set_hwreg(adapter(0), media_status, &joined);
}

/// Yields until `changed`, or until `due` on the clock of `now_ms`. ulong.max waits for as long as it takes.
void wait_until(ulong due, scope bool delegate() nothrow @nogc changed)
{
    const now = now_ms();
    wait_for(due == ulong.max ? -1 : due > now ? cast(int)(due - now) : 1, () => changed() || now_ms() >= due);
}

/// The driver did not finish leaving a network or stopping its own. Only a reboot recovers it.
__gshared bool stuck;

/// Marks the radio stuck, and withdraws everything still waiting to use it.
void give_up()
{
    import urt.driver.ameba.wlan_ap : ap_stop;
    import urt.driver.ameba.wlan_sta : sta_end;

    stuck = true;
    sta_end();
    ap_stop();
}

enum StationState : uint
{
    linked   = 0x001,
    linking  = 0x080,
    scanning = 0x800,
}

/// Has the station look for networks on one band only, among the channels its region allows.
bool limit_channels(WifiBand band)
{
    // Offsets into the pinned driver's structures, read from its own rltk_wlan_set_customized_channel_plan.
    enum uint channel_list = 0x526, hal_data = 0x20c8, power_limit_2ghz = 0x3c, power_limit_5ghz = 0x3d;

    __gshared Channel[43] region;
    __gshared WifiBand current;
    auto a = adapter(0);
    if (!a)
        return false;
    // Kept from before the first scan, as the driver lets itself transmit wherever it hears a network.
    if (!region[0].number)
        region = *cast(Channel[43]*)(a + channel_list);
    if (band == current)
        return true;

    ubyte[2][14] low;
    ubyte[2][25] high;
    uint lows, highs;
    foreach (ref c; region)
    {
        if (c.number && c.number <= 14 && band != WifiBand._5ghz && lows < low.length)
            low[lows++] = [c.number, c.scan_type];
        else if (c.number > 14 && band != WifiBand._2_4ghz && highs < high.length)
            high[highs++] = [c.number, c.scan_type];
    }
    auto hal = *cast(ubyte**)(a + hal_data);
    if (!hal || !(lows + highs) ||
        rltk_wlan_set_customized_channel_plan(low.ptr, lows, high.ptr, highs, hal[power_limit_2ghz], hal[power_limit_5ghz]) != 0)
        return false;
    current = band;
    return true;
}

private struct Channel
{
    ubyte number, scan_type;
    ubyte[2] scan_state;
}

version (AmebaD)
    static assert(Request.Point.size.offsetof == 4);

version (AmebaD)
ulong now_ms()
    => get_time().ticks / msecs(1).ticks;

extern(C) int rltk_wlan_control(uint command, void* request);
extern(C) void rtw_hal_set_hwreg(void* adapter, ubyte variable, void* value);
extern(C) int rltk_wlan_set_customized_channel_plan(const(void)* low, uint lows, const(void)* high, uint highs, ubyte power_limit_2ghz, ubyte power_limit_5ghz);
