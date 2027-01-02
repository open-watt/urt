/// Stands in for Realtek's driver in the hosted tests of the station, access point and service.
/// Every request yields, as the driver's can, so other work runs in the middle of each step.
module urt.driver.ameba.wlan_model;

version (AmebaD) {}
else version (unittest):

import urt.driver.ameba.identity : set_test_identity;
import urt.driver.ameba.wifi;
import urt.driver.ameba.wlan_control;
import urt.driver.ameba.wlan_glue : WlanEvent, wifi_indication;
import urt.driver.ameba.wlan_station : fail_next_start, reset_station;
import urt.driver.vendor_tasks : service_tasks, task_create, task_sleep;
import urt.driver.wifi;
import urt.time : getTime, get_time, msecs;

nothrow @nogc:
package:

alias ApWpaNotify = void function(const(ubyte)[6] station, bool success) nothrow @nogc;

bool sta_wpa_begin(const(char)[] ssid, const(char)[] password)
    => true;
bool sta_wpa_derive()
    => true;
void sta_wpa_service() {}
bool sta_wpa_pending()
    => false;
bool sta_wpa_done()
    => true;
string sta_wpa_failure()
    => null;
void sta_wpa_end() {}

bool ap_wpa_begin(const(char)[] ssid, const(char)[] password)
    => true;
bool ap_wpa_derive()
    => true;
bool ap_wpa_start(ApWpaNotify notify)
    => true;
void ap_wpa_service() {}
bool ap_wpa_pending()
    => false;
ulong ap_wpa_due()
    => ulong.max;
bool ap_wpa_leave(const(ubyte)[6] station)
    => true;
void ap_wpa_end() {}

void monitor_set(WifiRawRxCallback callback) {}
void monitor_tune(ubyte channel) {}
void monitor_service(bool radio_free) {}
bool monitor_busy()
    => false;
ubyte radio_channel()
    => 0;
bool deliver_raw(ref size_t budget)
    => false;
uint take_raw_drops()
    => 0;
bool raw_tx(const(ubyte)[] frame)
    => false;

ulong now_ms()
    => get_time().ticks / msecs(1).ticks + skipped_ms;

ubyte* adapter(int index)
{
    if (index)
        return ap_structures.ptr;
    *cast(ubyte**)(structures.ptr + 0x20c8) = structures.ptr;
    // Channels 1 and 6, active, and 36, passive.
    static immutable ubyte[12] list = [1, 1, 0, 0, 6, 1, 0, 0, 36, 0, 0, 0];
    structures[0x526 .. 0x526 + list.length] = list[];
    return structures.ptr;
}

private:

align(16) __gshared ubyte[0x20d8] structures;
align(16) __gshared ubyte[0x628] ap_structures;
__gshared ulong skipped_ms;
__gshared char[33] network = 0;
__gshared char[33] own_network = 0;
__gshared bool beaconing;
__gshared uint ap_mode = mode_station;
__gshared bool served;              // the firmware passes on the station's traffic
__gshared ubyte[4] scanned;         // the channels the station may use
__gshared uint scanned_count = 3;
__gshared ubyte offered = 6;        // where the network is
__gshared uint joins, leaves, ap_starts, requests;
__gshared uint linking_ms;          // how long a join takes
__gshared uint stopping_ms;         // how long the access point takes to stop
__gshared bool hold_scan;           // scans until released, then finds nothing
__gshared bool hold_link;           // does not act on a request to leave
__gshared bool refuse_stop;         // of the access point
__gshared ubyte stray_channel;      // reported for the access point
__gshared ubyte asked_channel;      // for the access point
__gshared uint stop_at;             // the request during which the radio is switched off
__gshared uint connected, disconnected, started, stopped;

static immutable ubyte[6] station_peer = [2, 0, 0, 0, 0, 1];

extern(C) ubyte rltk_wlan_running(ubyte index)
    => 1;

extern(C) int rltk_wlan_is_connected_to_ap()
    => joined ? 0 : -1;

extern(C) int rltk_wlan_set_wpa_mode(const(char)* name, uint mode)
    => 0;

extern(C) int rltk_wlan_set_customized_channel_plan(const(void)* low, uint lows, const(void)* high, uint highs, ubyte, ubyte)
{
    scanned_count = lows + highs;
    foreach (i; 0 .. lows)
        scanned[i] = (cast(const(ubyte)*)low)[i * 2];
    foreach (i; 0 .. highs)
        scanned[lows + i] = (cast(const(ubyte)*)high)[i * 2];
    return 0;
}

extern(C) int rltk_wlan_control(uint command, void* request)
{
    auto r = cast(Request*)request;
    const index = r.device[4] - '0';
    if (++requests == stop_at)
        wifi_hw_set_mode(0, WifiMode.none);
    switch (command)
    {
        case Command.set_ssid:
            assert(!index && r.point.size, "joined a network without a name");
            ++joins;
            network[0 .. r.point.size] = (cast(char*)r.point.data)[0 .. r.point.size];
            state = StationState.linking;
            assert(task_create(&finish_join, "driver-join", 8192, null, 6));
            break;
        case Command.set_bssid:
            static immutable ubyte[8] disconnect = [0, 1, 0, 0, 0, 0, 0, 1];
            if (r.bytes[0 .. 8] != disconnect)
                return -22;
            if (!joined || hold_link)
                break; // ignored, though it claims success
            ++leaves;
            state = 0;
            break;
        case Command.set_ap_ssid:
            assert(index && r.point.size, "started a network without a name");
            assert(!joined || offered <= 14, "started a network on the 5 GHz channel of another");
            assert(!joined || served, "cut the station off while preparing a network");
            ++ap_starts;
            own_network[0 .. r.point.size] = (cast(char*)r.point.data)[0 .. r.point.size];
            beaconing = true;
            served = false;
            wifi_indication(WlanEvent.softap_start, null, 0, 0);
            break;
        case Command.set_mode:
            if (!index)
                break;
            // It looks the same as the station's.
            static immutable ubyte[8] nobody = 0;
            if (r.mode != ap_mode && !(refuse_stop && r.mode != mode_master))
                wifi_indication(WlanEvent.disconnect, cast(char*)nobody.ptr, 8, 0);
            if (r.mode == mode_master)
            {
                assert(!beaconing, "started a network over another");
                ap_mode = mode_master;
                ap_state = 0x10;
                assert(task_create(&finish_start, "driver-start", 8192, null, 6));
            }
            else if (refuse_stop)
                return -22;
            else if (ap_state)
            {
                ap_mode = r.mode;
                ap_state = 0;
                assert(task_create(&finish_stop, "driver-stop", 8192, null, 6));
            }
            break;
        case Command.get_mode:
            r.mode = mode_master;
            break;
        case Command.set_freq:
            assert(index);
            asked_channel = r.bytes[6];
            break;
        case Command.get_freq:
            r.bytes[6] = index && stray_channel ? stray_channel : joined ? offered : 6;
            break;
        case Command.get_bssid:
            r.bytes[2 .. 8] = index ? own_address() : station_peer;
            break;
        case Command.get_ssid:
            auto name = index ? own_network[] : network[];
            (cast(char*)r.point.data)[0 .. 32] = name[0 .. 32];
            r.point.size = 0;
            while (name[r.point.size])
                ++r.point.size;
            r.point.flags = 1;
            break;
        case Command.get_encoding:
            (cast(Encoding*)r.point.data).algorithm = alg_none;
            break;
        default:
            break;
    }
    task_sleep(0);
    return 0;
}

extern(C) void finish_join(void*)
{
    const begun = now_ms();
    if (hold_scan)
    {
        state = StationState.scanning;
        while (hold_scan)
            task_sleep(0);
        state = 0;
        wifi_indication(WlanEvent.no_network, null, 0, 0);
        return;
    }
    do
        task_sleep(0);
    while (now_ms() - begun < linking_ms);
    state = 0;
    foreach (c; scanned[0 .. scanned_count])
        if (c == offered)
            state = StationState.linked;
    served = joined;
    if (joined)
        wifi_indication(WlanEvent.connect, cast(char*)station_peer.ptr, 6, 0);
    else
        wifi_indication(WlanEvent.no_network, null, 0, 0);
}

extern(C) void rtw_hal_set_hwreg(void* adapter, ubyte variable, void* value)
{
    assert(adapter == structures.ptr && variable == 0x48 && joined);
    served = *cast(ushort*)value == 1;
}

// The interface changes its mode at once, and the radio follows later.
extern(C) void finish_start(void*)
{
    task_sleep(0);
    served = false;
    ap_role = 3;
}

extern(C) void finish_stop(void*)
{
    const begun = now_ms();
    do
        task_sleep(0);
    while (now_ms() - begun < stopping_ms);
    served = false;
    ap_role = 2;
    beaconing = false;
}

ref uint ap_state()
    => *cast(uint*)(ap_structures.ptr + 0x10);

ref uint ap_role()
    => *cast(uint*)(ap_structures.ptr + 0x624);

ref uint state()
    => *cast(uint*)(structures.ptr + 0x10);

bool joined()
    => state == StationState.linked;

ubyte[6] own_address()
{
    ubyte[6] mac;
    assert(wifi_hw_get_mac(0, WifiVif.ap, mac));
    return mac;
}

void on_event(Wifi, WifiEvent event, const(void)*)
{
    switch (event)
    {
        case WifiEvent.sta_connected:
            ++connected;
            break;
        case WifiEvent.sta_disconnected:
            ++disconnected;
            break;
        case WifiEvent.ap_started:
            ++started;
            break;
        case WifiEvent.ap_stopped:
            ++stopped;
            break;
        default:
            break;
    }
}

/// Services the radio until `done`, or for two seconds.
bool run(scope bool delegate() nothrow @nogc done)
{
    const limit = getTime() + 2000.msecs;
    while (!done())
    {
        if (getTime() >= limit)
            return false;
        wifi_hw_service(0, 8);
    }
    return true;
}

void run_for(uint ms)
{
    const end = getTime() + ms.msecs;
    run(() => getTime() >= end);
}

/// The radio has given up, and stays that way until a reboot.
void expect_failure()
{
    assert(run(() => wifi_hw_failed(0)) && run(() => wifi_hw_stop(0)));
    assert(!wifi_hw_set_mode(0, WifiMode.sta));
    wifi_hw_close(0);
    WifiConfig cfg;
    assert(!wifi_hw_open(0, cfg));
    restart_service();
    reset_station();
}

void open_radio(WifiBand band = WifiBand.any)
{
    WifiConfig cfg;
    cfg.band = band;
    assert(wifi_hw_open(0, cfg));
    wifi_hw_set_event_callback(0, &on_event);
    assert(run(() => !wifi_hw_starting(0)));
    connected = disconnected = started = stopped = joins = leaves = ap_starts = requests = stop_at = 0;
}

void close_radio()
{
    assert(run(() => wifi_hw_stop(0)));
    assert(!joined && !beaconing);
    wifi_hw_close(0);
}

bool join(const(char)[] ssid = "network")
{
    WifiStaConfig cfg;
    cfg.ssid = ssid;
    return wifi_hw_sta_configure(0, cfg) && wifi_hw_sta_connect(0);
}

bool start_ap(const(char)[] ssid = "own", ubyte channel = 0)
{
    WifiApConfig cfg;
    cfg.ssid = ssid;
    cfg.channel = channel;
    cfg.auth = WifiAuth.open;
    return wifi_hw_ap_configure(0, cfg);
}

unittest
{
    static immutable ubyte[6] factory = [0, 0x11, 0x22, 0x33, 0x44, 0x55];

    // A radio closed while it starts goes on starting until that is done.
    reset_station();
    set_test_identity(factory);
    WifiConfig cfg;
    assert(wifi_hw_open(0, cfg) && wifi_hw_starting(0) && !wifi_hw_stop(0));
    assert(run(() => wifi_hw_stop(0)) && !wifi_hw_starting(0) && !wifi_hw_failed(0));
    wifi_hw_close(0);

    // Bluetooth may start the radio first. Opening it later still asks for service, which a capture needs.
    static bool asked;
    static void on_ready()
    {
        asked = true;
    }
    assert(wifi_hw_open(0, cfg) && !wifi_hw_starting(0));
    wifi_hw_set_ready_callback(&on_ready);
    assert(asked);
    wifi_hw_set_ready_callback(null);
    close_radio();

    // A request withdrawn before its fibre first runs never reaches the driver.
    open_radio();
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && join() && start_ap());
    assert(wifi_hw_set_mode(0, WifiMode.none));
    assert(run(() => wifi_hw_stop(0)) && !requests);

    // One that replaces it at once is still honoured, and only that one.
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && join("old") && start_ap("old"));
    assert(wifi_hw_set_mode(0, WifiMode.none));
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && join() && start_ap());
    assert(run(() => connected && started) && joins == 1 && ap_starts == 1);
    assert(network[0 .. 7] == "network" && own_network[0 .. 3] == "own");

    // So is one that replaces a network already in use.
    assert(wifi_hw_set_mode(0, WifiMode.none));
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && join() && start_ap());
    assert(run(() => connected == 2 && started == 2) && leaves == 1);
    close_radio();

    // Switching off in the middle of any request leaves nothing running.
    foreach (at; 1 .. 16)
    {
        open_radio();
        assert(wifi_hw_set_mode(0, WifiMode.apsta) && join() && start_ap());
        stop_at = at;
        run(() => requests >= stop_at);
        const before = connected + started;
        close_radio();
        assert(connected + started <= before + 1);
        assert(joins == leaves);
    }

    // The driver ignores a request to leave while it is joining, however long that takes.
    static immutable uint[2] durations = [50, 350];
    foreach (ms; durations)
    {
        open_radio();
        linking_ms = ms;
        assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
        assert(run(() => (state & StationState.linking) != 0));
        assert(wifi_hw_set_mode(0, WifiMode.none));
        assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
        assert(run(() => connected != 0) && joins == 2 && leaves == 1);
        close_radio();
        linking_ms = 0;
    }

    // A scan has to end before the next join, or its result would be taken for that of the join.
    open_radio();
    hold_scan = true;
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
    assert(run(() => state == StationState.scanning));
    assert(wifi_hw_set_mode(0, WifiMode.none));
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
    run_for(300);
    assert(joins == 1);
    hold_scan = false;
    assert(run(() => connected != 0) && joins == 2 && !disconnected);
    close_radio();

    // One that never ends is a failure, however long ago it was asked to.
    open_radio();
    hold_scan = true;
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
    assert(run(() => state == StationState.scanning));
    assert(wifi_hw_set_mode(0, WifiMode.none));
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
    run_for(50);
    skipped_ms += 60_000;
    run_for(300);
    assert(joins == 1 && !connected);
    hold_scan = false;
    run_for(50);
    assert(joins == 1 && !connected);
    expect_failure();
}

unittest
{
    // An access point waits for the station to have left its 5 GHz network.
    open_radio();
    offered = 36;
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join() && run(() => connected != 0));
    hold_link = true;
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && start_ap());
    run_for(300);
    assert(joined && !ap_starts && !started);
    hold_link = false;
    assert(run(() => started != 0) && !joined && wifi_hw_get_channel(0) == 6);
    offered = 6;
    close_radio();

    // It does not come up on any other 5 GHz channel either.
    open_radio();
    stray_channel = 36;
    assert(wifi_hw_set_mode(0, WifiMode.ap) && start_ap());
    assert(run(() => stopped != 0) && !started);
    stray_channel = 0;
    close_radio();

    // The next one waits until the radio has stopped the last.
    open_radio();
    stopping_ms = 350;
    assert(wifi_hw_set_mode(0, WifiMode.ap) && start_ap() && run(() => started != 0));
    assert(wifi_hw_set_mode(0, WifiMode.none));
    assert(wifi_hw_set_mode(0, WifiMode.ap) && start_ap());
    assert(run(() => started == 2) && ap_starts == 2);
    close_radio();
    stopping_ms = 0;

    // One that does not stop is never reported as stopped, but as a failure.
    open_radio();
    assert(wifi_hw_set_mode(0, WifiMode.ap) && start_ap() && run(() => started != 0));
    refuse_stop = true;
    assert(wifi_hw_set_mode(0, WifiMode.none));
    run_for(300);
    assert(!wifi_hw_stop(0) && beaconing);
    skipped_ms += 60_000;
    expect_failure();
    refuse_stop = beaconing = false;
    ap_state = ap_role = 0;
    ap_mode = mode_station;

    // An access point waiting for a station that never leaves is given up with it.
    open_radio();
    offered = 36;
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join() && run(() => connected != 0));
    hold_link = true;
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && start_ap());
    run_for(50);
    skipped_ms += 15_000; // less than the access point itself allows
    assert(run(() => stopped != 0));
    run_for(50);
    assert(joined && !started && ap_mode == mode_station);
    expect_failure();
    hold_link = false;
    offered = 6;

    // A joined station leaves when the access point beside it does not stop.
    open_radio();
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && join() && start_ap());
    assert(run(() => connected && started));
    refuse_stop = true;
    assert(wifi_hw_set_mode(0, WifiMode.sta));
    run_for(50);
    assert(joined);
    skipped_ms += 60_000;
    expect_failure();
    assert(!joined && leaves == 1);
    refuse_stop = beaconing = false;
    ap_state = ap_role = 0;
    ap_mode = mode_station;
}

unittest
{
    // The radio's band decides where the station looks.
    open_radio(WifiBand._2_4ghz);
    offered = 36;
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
    assert(run(() => disconnected != 0) && !connected && scanned_count == 2);
    close_radio();
    open_radio(WifiBand._5ghz);
    assert(!wifi_hw_set_mode(0, WifiMode.apsta) && !wifi_hw_set_mode(0, WifiMode.ap));
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
    assert(run(() => connected != 0) && scanned_count == 1 && wifi_hw_get_channel(0) == 36);
    close_radio();

    // The station leaves a 5 GHz network when an access point is wanted, and rejoins on 2.4 GHz.
    open_radio();
    assert(wifi_hw_set_mode(0, WifiMode.sta) && join());
    assert(run(() => connected != 0) && scanned_count == 3 && wifi_hw_get_channel(0) == 36);
    assert(wifi_hw_set_mode(0, WifiMode.apsta));
    assert(run(() => disconnected != 0));
    assert(join() && start_ap());
    assert(run(() => disconnected == 2 && started) && scanned_count == 2 && connected == 1);
    offered = 6;
    assert(join() && run(() => connected == 2));

    // One already on 2.4 GHz stays there, while the access point comes and goes.
    const left = leaves;
    assert(wifi_hw_set_mode(0, WifiMode.sta) && wifi_hw_set_mode(0, WifiMode.apsta) && start_ap());
    assert(run(() => started == 2) && served && wifi_hw_set_mode(0, WifiMode.sta));
    run_for(300);
    assert(!beaconing && joined && served && disconnected == 2 && leaves == left);

    // A network that is lost without a word is still noticed.
    state = 0;
    assert(run(() => disconnected == 3));
    close_radio();

    // With the access point first, the station never tries 5 GHz.
    open_radio();
    offered = 36;
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && start_ap() && run(() => started != 0));
    assert(join() && run(() => disconnected != 0) && !connected && scanned_count == 2);
    offered = 6;
    close_radio();
}

unittest
{
    // An access point uses the channel it asks for, or the radio's if it asks for none.
    static bool uses(ubyte asked, ubyte expected)
    {
        asked_channel = 0;
        return wifi_hw_set_mode(0, WifiMode.ap) && start_ap("own", asked) &&
            run(() => asked_channel == expected) && wifi_hw_set_mode(0, WifiMode.none);
    }
    WifiConfig cfg;
    cfg.channel = 11;
    assert(wifi_hw_open(0, cfg) && run(() => !wifi_hw_starting(0)));
    assert(uses(0, 11) && uses(6, 6) && uses(0, 11));
    assert(wifi_hw_set_channel(0, 3) && uses(0, 3));
    assert(wifi_hw_set_mode(0, WifiMode.ap) && !start_ap("own", 14) && !start_ap("own", 36));
    close_radio();

    open_radio();
    assert(uses(0, 1));

    // A joined station decides instead.
    assert(wifi_hw_set_mode(0, WifiMode.apsta) && join() && run(() => connected != 0));
    asked_channel = 0;
    assert(start_ap("own", 11) && run(() => started != 0) && asked_channel == 6);
    close_radio();
}

unittest
{
    // A failed start is reported, and lasts until a reboot.
    restart_service();
    reset_station();
    fail_next_start();
    WifiConfig cfg;
    assert(wifi_hw_open(0, cfg));
    assert(run(() => wifi_hw_failed(0)) && !wifi_hw_starting(0));
    assert(!wifi_hw_set_mode(0, WifiMode.sta) && wifi_hw_stop(0));
    wifi_hw_close(0);
    assert(!wifi_hw_open(0, cfg));
    restart_service();
    reset_station();
}
