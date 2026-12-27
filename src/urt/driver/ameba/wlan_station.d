module urt.driver.ameba.wlan_station;

import urt.driver.ameba.identity : efuse_mac_offset, read_wlan_map;
import urt.driver.vendor_tasks : in_task;

nothrow @nogc:


/// Addresses of a driver interface. The SDK consults them for power-saving offloads.
struct WlanNetif
{
    void* device;
    ubyte[6] mac;
    ubyte[4] ip;
    ubyte[4] gateway;
    ubyte[4] netmask;
}

__gshared WlanNetif[2] wlan_netif;

extern(C) void rltk_wlan_set_netif_info(int netif, void* device, ubyte* mac)
{
    if (netif < 0 || netif >= wlan_netif.length || !mac)
        return;
    wlan_netif[netif].device = device;
    wlan_netif[netif].mac = mac[0 .. 6];
}

version (AmebaD)
{
    version (AmebaWlan)
        version = Station;
}
else version (unittest)
    version = Station;

version (Station):

/// Starts the station interface wlan0 and the access point interface wlan1. Call from a vendor
/// task, once per boot. Neither transmits until it is told to join or start a network.
/// Returns null on success, or a diagnostic for the caller.
string start_wlan()
{
    if (!in_task())
        return "WLAN startup requires a vendor task";
    if (state == State.failed)
        return reboot_required;
    if (state != State.idle)
        return "WLAN already initialized or starting";

    align(4) ubyte[1024] snapshot;
    if (!read_wlan_map(snapshot.ptr))
        return "WLAN requires a readable eFuse map and a valid factory MAC or flash UID";

    state = State.starting;
    clear_station_address();
    delivered = false;
    {
        startup_map = snapshot.ptr;
        scope(exit) startup_map = null;
        if (rltk_wlan_init(0, concurrent_mode) != 0 || rltk_wlan_init(1, concurrent_mode) != 0)
        {
            // Failed probe has no initialized interface to deinit. The SDK
            // does not establish ownership of all partial allocations.
            state = State.failed;
            clear_station_address();
            return reboot_required;
        }
    }

    // The SDK can ignore map failure and select its own address. Require
    // both delivery and the fresh post-probe netif callback before start.
    const expected = snapshot[efuse_mac_offset .. efuse_mac_offset + 6];
    if (!delivered || !wlan_netif[0].device || wlan_netif[0].mac[] != expected ||
        !wlan_netif[1].device || (wlan_netif[1].mac[0] & 1) || wlan_netif[1].mac == wlan_netif[0].mac)
    {
        release_station();
        return "WLAN did not confirm the interface addresses";
    }
    if (rltk_wlan_start(0) != 0 || rltk_wlan_start(1) != 0)
    {
        release_station();
        return "WLAN interface start failed";
    }
    state = State.started;
    return null;
}

private:

enum concurrent_mode = 3; // RTW_MODE_STA_AP
enum reboot_required = "WLAN initialization failed, reboot required before another probe";
enum State { idle, starting, started, failed }
__gshared State state;
__gshared const(ubyte)* startup_map;
__gshared bool delivered;

void clear_station_address()
{
    foreach (ref n; wlan_netif)
    {
        n.device = null;
        n.mac[] = 0;
    }
}

void release_station()
{
    rltk_wlan_deinit();
    clear_station_address();
    state = State.failed; // Deinit does not establish that callbacks have retired.
}

extern(C) uint EFUSE_LogicalMap_Read(ubyte* map)
{
    if (!startup_map)
        return read_wlan_map(map);
    map[0 .. 1024] = startup_map[0 .. 1024];
    delivered = true;
    return 1;
}

version (AmebaD)
{
    extern(C) int rltk_wlan_init(int index, int mode);
    extern(C) int rltk_wlan_start(int index);
    extern(C) void rltk_wlan_deinit();
}
else version (unittest)
{
    import urt.driver.ameba.identity : set_test_identity, check_test_identity;
    import urt.driver.vendor_tasks : service_tasks, task_create, task_sleep;

    enum Scenario { success, partial, skipped, absent, mismatch, same_address, start_error }
    __gshared Scenario scenario;
    __gshared uint probes, starts, releases;
    __gshared bool finished;
    static immutable ubyte[6] factory = [0, 0x11, 0x22, 0x33, 0x44, 0x55];

    extern(C) int rltk_wlan_init(int index, int mode)
    {
        assert(index == probes && mode == concurrent_mode && state == State.starting && startup_map);
        ++probes;
        task_sleep(0);
        assert(start_wlan() !is null);
        ubyte[6] selected = factory;
        if (scenario != Scenario.skipped)
        {
            ubyte[1024] map;
            assert(EFUSE_LogicalMap_Read(map.ptr));
            assert(map[] == startup_map[0 .. 1024] && map[1023] == 0x5a);
            selected[] = map[efuse_mac_offset .. efuse_mac_offset + 6];
        }
        if (scenario == Scenario.partial)
            return -1;
        if (scenario == Scenario.mismatch)
            selected[5] ^= 1;
        if (index && scenario != Scenario.same_address)
            selected[0] ^= 2;
        if (scenario != Scenario.absent)
            rltk_wlan_set_netif_info(index, &probes, selected.ptr);
        return 0;
    }

    extern(C) int rltk_wlan_start(int index)
    {
        assert(index == starts && !startup_map && delivered);
        ++starts;
        return scenario == Scenario.start_error ? -1 : 0;
    }

    extern(C) void rltk_wlan_deinit()
    {
        assert(!startup_map);
        ++releases;
    }

    package void fail_next_start()
    {
        scenario = Scenario.partial;
    }

    package void reset_station()
    {
        state = State.idle;
        scenario = Scenario.success;
        probes = starts = releases = 0;
        clear_station_address();
    }

    extern(C) void exercise(void*)
    {
        // Without a usable address the driver is never entered, and a later try is allowed.
        ubyte[6] erased = 0xff;
        set_test_identity(factory, false);
        assert(start_wlan() !is null);
        set_test_identity(factory, true, false);
        assert(start_wlan() !is null);
        set_test_identity(erased, true, true, false);
        assert(start_wlan() !is null);
        set_test_identity(erased, true, true, true, true);
        assert(start_wlan() !is null);
        assert(!probes && state == State.idle);

        // Any failure after that needs a reboot.
        static immutable Scenario[6] failures = [Scenario.partial, Scenario.skipped, Scenario.absent,
            Scenario.mismatch, Scenario.same_address, Scenario.start_error];
        foreach (failure; failures)
        {
            reset_station();
            scenario = failure;
            set_test_identity(factory);
            assert(start_wlan() !is null && !startup_map);
            assert(releases == (failure != Scenario.partial) && !wlan_netif[0].device && !wlan_netif[1].device);
            scenario = Scenario.success;
            assert(start_wlan() == reboot_required);
        }

        reset_station();
        set_test_identity(factory);
        assert(start_wlan() is null && wlan_netif[0].mac == factory && probes == 2 && starts == 2);
        check_test_identity(0);
        assert(start_wlan() !is null && probes == 2);

        reset_station();
        set_test_identity(erased);
        static immutable ubyte[6] generated = [2, 0x13, 0x37, 0x54, 0x32, 0x10];
        assert(start_wlan() is null && wlan_netif[0].mac == generated);
        finished = true;
    }

    unittest
    {
        assert(start_wlan() !is null && !probes);
        assert(task_create(&exercise, "station", 32 * 1024, null, 6));
        foreach (i; 0 .. 40)
            service_tasks();
        assert(finished);
        reset_station();
    }
}
