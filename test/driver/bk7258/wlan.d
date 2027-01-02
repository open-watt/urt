// The BK7258 Wi-Fi driver, with its tasks, over a radio that can keep a request waiting.
module fixture;

import urt.driver.bk7231.pbuf : input;
import urt.driver.bk7258.wifi;
import urt.driver.four_address : announcement;
import urt.driver.vendor_tasks : task_sleep;
import urt.driver.wifi;
import urt.mem.pagepool : page_alloc;
import urt.time : get_time, msecs;

nothrow @nogc:

extern(C) void app_init_drivers()
{
}

// The OTP is empty, and time passes with each look at the cycle counter.
uint mmio_read(size_t addr)
    => addr == 0xe000_1004 ? cycles += 1000 : 0;

void mmio_write(size_t, uint)
{
}

int main()
{
    WifiConfig config;
    assert(wifi_hw_open(0, config));
    run_until(() => !wifi_hw_starting(0));

    station_after_cancelled_access_point();
    copied_broadcasts();
    cancelled_before_it_opens();
    scan_during_open();
    counted_scan_results();

    import core.stdc.stdio : printf;
    printf("BK7258 Wi-Fi driver passed\n");
    return 0;
}


private:

enum WifiVif second = cast(WifiVif)(WifiVif.ap + 1);
enum ubyte station_vif = 0;     // the first place in the MAC, which the station gets when it is alone
static immutable ubyte[6] network = [2, 0, 0, 0, 9, 9];

struct Heard
{
    ubyte last, channel;
}
static immutable Heard[4] heard_networks = [Heard(9, 6), Heard(1, 36), Heard(2, 1), Heard(3, 11)];

struct Place
{
    bool used, ap;
    ubyte[6] mac;
}

__gshared Place[2] places;
__gshared bool hold;
__gshared uint cycles, opens, scans;
__gshared ubyte scanned;
__gshared bool four_address;
__gshared uint heard;

void run(uint ms)
{
    for (const begun = get_time(); get_time() - begun < ms.msecs;)
        wifi_hw_service(0, 32);
}

void run_until(bool function() nothrow @nogc done)
{
    for (const begun = get_time(); !done();)
    {
        assert(get_time() - begun < 5000.msecs, "the driver is stuck");
        wifi_hw_service(0, 32);
    }
}

bool idle()
    => wifi_hw_stop(0);

bool online()
{
    WifiStaLinkInfo info;
    return wifi_hw_get_sta_link_info(0, info);
}

void start_second()
{
    WifiApConfig config = {ssid: "second", auth: WifiAuth.open, channel: 6};
    assert(wifi_hw_set_mode(0, WifiMode.ap) && wifi_hw_ap_configure(0, second, config));
}

void start_station()
{
    WifiStaConfig config = {ssid: "net"};
    config.four_address = true;
    assert(wifi_hw_set_mode(0, WifiMode.sta) && wifi_hw_sta_configure(0, config) && wifi_hw_sta_connect(0));
}

/// Both have the same address, and the access point is still opening when the station asks.
void station_after_cancelled_access_point()
{
    hold = true;
    start_second();
    run_until(() => opens == 1);
    assert(!wifi_hw_set_mode(0, WifiMode.sta) && wifi_hw_ap_stop(0, second));
    start_station();
    run(20);
    assert(opens == 1, "the station waits");
    hold = false;
    run_until(&online);
    assert(opens == 2 && places[0].used != places[1].used);
    run_until(&idle);
    assert(!places[0].used && !places[1].used);

    // The station may also give up while it waits.
    hold = true;
    start_second();
    run_until(() => opens == 3);
    wifi_hw_ap_stop(0, second);
    start_station();
    run(20);
    assert(wifi_hw_sta_disconnect(0));
    hold = false;
    run_until(&idle);
    assert(opens == 3 && !places[0].used && !places[1].used);
}

/// An access point can send some of its broadcasts with four addresses, and others only as ordinary frames.
void copied_broadcasts()
{
    static void count(Wifi, WifiVif, const(ubyte)[]) nothrow @nogc
    {
        ++heard;
    }

    wifi_hw_set_rx_callback(0, &count);
    start_station();
    run_until(&online);
    hear(1, false);
    hear(1, true);
    assert(heard == 1, "the first copy with four addresses comes second");
    hear(2, true);
    hear(3, false);
    assert(heard == 3, "an ordinary broadcast after one with four addresses");
    hear(3, true);
    hear(2, false);
    assert(heard == 3, "copies");

    // None of these is the access point's reply, so the next ordinary broadcast still counts.
    ubyte[6] own;
    assert(wifi_hw_get_mac(0, WifiVif.sta, own));
    static immutable ubyte[6] other = [2, 0, 0, 0, 9, 8];
    ubyte[60] unrelated = announcement(own, network, true);
    unrelated[14 .. $] = 0;
    not_a_reply(unrelated, true, 4);
    not_a_reply(announcement(own, network, false), true, 5);
    not_a_reply(announcement(own, network, true), false, 6);
    not_a_reply(announcement(other, network, true), true, 7);
    not_a_reply(announcement(own, other, true), true, 8);

    const before = heard;
    const reply = announcement(own, network, true);
    receive(reply, true);
    assert(heard == before, "the reply is for the driver");
    hear(9, false);
    assert(heard == before);
    hear(9, true);
    assert(heard == before + 1);
    run_until(&idle);
}

void not_a_reply(const ubyte[60] frame, bool has_four_addresses, ubyte n)
{
    const before = heard;
    receive(frame, has_four_addresses);
    hear(n, false);
    assert(heard == before + 2);
}

void hear(ubyte n, bool has_four_addresses)
{
    ubyte[60] frame = n;
    frame[0 .. 6] = 0xff;
    frame[6 .. 12] = network;
    frame[11] = n;
    receive(frame, has_four_addresses);
}

void receive(ref const ubyte[60] frame, bool has_four_addresses)
{
    if (has_four_addresses)
        urt_four_address_heard(0, true);
    else if ((frame[0] & 1) && urt_ignores_broadcast(0, frame.ptr + 6))
        return;
    four_address = has_four_addresses;
    auto page = page_alloc(frame.length);
    (cast(ubyte[])page.data)[] = frame;
    input(station_vif, page);
    wifi_hw_service(0, 32);
}

void cancelled_before_it_opens()
{
    const before = opens;
    WifiScanConfig any;
    hold = true;
    assert(wifi_hw_scan_start(0, any));
    run_until(() => places[0].used);    // the scan borrows a station
    start_second();
    run(20);
    assert(wifi_hw_ap_stop(0, second));
    hold = false;
    run_until(&idle);
    assert(opens == before + 1 && !places[0].used && !places[1].used);
}

void scan_during_open()
{
    __gshared uint before, scans_before;
    before = opens;
    scans_before = scans;
    WifiScanConfig any;
    hold = true;
    start_second();
    run_until(() => opens == before + 1);
    assert(wifi_hw_scan_start(0, any));
    run(20);
    assert(opens == before + 1 && scans == scans_before, "the scan waits");
    hold = false;
    run_until(() => scans == scans_before + 1);
    assert(opens == before + 1 && places[scanned].ap, "and then uses the access point's interface");
    run_until(&idle);
}

void counted_scan_results()
{
    __gshared bool done;
    wifi_hw_set_event_callback(0, (Wifi, WifiEvent event, const(void)*) {
        assert(event == WifiEvent.scan_done);
        WifiScanResult[4] rows;
        rows[2].channel = 99;
        assert(wifi_hw_scan_get_results(0, null) == 3, "the 5 GHz network does not count");
        assert(wifi_hw_scan_get_results(0, rows[0 .. 2]) == 3 && rows[2].channel == 99);
        assert(wifi_hw_scan_get_results(0, rows[0 .. 3]) == 3);
        foreach (i, ref row; rows[0 .. 3])
        {
            const expected = heard_networks[i ? i + 1 : 0];
            assert(row.bssid[5] == expected.last && row.channel == expected.channel && row.ssid == "net");
        }
        assert(wifi_hw_scan_get_results(0, rows[]) == 3);
        done = true;
    });
    WifiScanConfig low;
    low.band = WifiBand._2_4ghz;
    assert(wifi_hw_scan_start(0, low));
    run_until(() => done);
    wifi_hw_set_event_callback(0, null);
    run_until(&idle);
}


extern(C):

void urt_four_address_heard(ubyte peer, bool encrypted);
bool urt_ignores_broadcast(ubyte peer, const(ubyte)* source);
void bk7258_wlan_scanned();
void bk7258_wlan_joined(uint status, const(ubyte)* bssid, uint peer);
void bk7258_wlan_left(uint reason);

int bk7258_wlan_add(const(ubyte)* mac, bool ap, ubyte* vif)
{
    ++opens;
    foreach (ref p; places)
        assert(!p.used || p.mac != mac[0 .. 6], "two interfaces have one address");
    foreach (i, ref p; places)
        if (!p.used)
        {
            p = Place(true, ap, mac[0 .. 6]);
            while (hold)
                task_sleep(1);
            *vif = cast(ubyte)i;
            return 0;
        }
    return 1;
}

int bk7258_wlan_remove(ubyte vif)
{
    assert(places[vif].used);
    places[vif] = Place.init;
    return 0;
}

int bk7258_wlan_scan(ubyte vif, const(char)*, ubyte, const(ubyte)*, ubyte)
{
    ++scans;
    scanned = vif;
    while (hold)
        task_sleep(1);
    bk7258_wlan_scanned();
    return 0;
}

void bk7258_wlan_networks(void function(void*, const(void)*) nothrow @nogc found, void* context)
{
    static struct Network
    {
        const(ubyte)* address, elements;
        ushort length, capabilities;
        short rssi;
        ubyte channel;
    }
    static immutable ubyte[5] name = [0, 3, 'n', 'e', 't'];
    foreach (heard; heard_networks)
    {
        ubyte[6] address = network;
        address[5] = heard.last;
        const Network n = {address.ptr, name.ptr, name.length, 1, -40, heard.channel};
        found(context, &n);
    }
}

int bk7258_wlan_join(ubyte, const(char)*, ubyte, const(ubyte)* bssid, ubyte, const(ubyte)*, ubyte)
{
    bk7258_wlan_joined(0, bssid, 0);
    return 0;
}

int bk7258_wlan_leave(ubyte, ushort reason)
{
    bk7258_wlan_left(reason);
    return 0;
}

// The networks here are open.
int urt_aes_ecb_encrypt(const(ubyte)*, size_t, const(ubyte)*, ubyte*) => -1;
int urt_aes_ecb_decrypt(const(ubyte)*, size_t, const(ubyte)*, ubyte*) => -1;
int urt_rng_random(ubyte*, size_t) => -1;

int bk7258_wlan_init() => 0;
int bk7258_wlan_authorize(ubyte) => 0;
int bk7258_wlan_rssi(ubyte) => -40;
uint bk7258_wlan_idle(ubyte) => 0;
int bk7258_wlan_start_ap(ubyte, ubyte, const(ubyte)*, ushort, ushort, bool) => 0;
int bk7258_wlan_stop_ap(ubyte) => 0;
int bk7258_wlan_add_client(ubyte, const(ubyte)*, ushort, const(ubyte)*, ubyte, ubyte*) => 1;
int bk7258_wlan_remove_client(ubyte) => 0;
int bk7258_wlan_probe_client(ubyte, ubyte) => 0;
int bk7258_wlan_send_management(ubyte, const(ubyte)*, ushort) => 0;
bool bk7258_wlan_cancel_scan() => false;
int bk7258_wlan_add_key(ubyte, ubyte, ubyte, const(ubyte)*) => 0;
int bk7258_wlan_tap(bool) => 0;
int bk7258_wlan_tune(const(ubyte)*, ubyte) => 0;
int bk7258_wlan_untune() => 0;
ubyte bk7258_wlan_sender() => 0;
bool bk7258_wlan_four_address() => four_address;
int bk7258_wlan_send(ubyte, ubyte, const(ubyte)*, ushort) => 0;
