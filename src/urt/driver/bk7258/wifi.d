/// BK7258 WLAN service: two access points, or one beside a station, and raw capture on one channel. The BK7239N adds
/// 5 GHz.
module urt.driver.bk7258.wifi;

import urt.driver.bk7258.wake : Radio, set_wake, wake_radios;
import urt.driver.bk7258.wlan_ap;
import urt.driver.bk7258.wlan_link;
import urt.driver.bk7258.wlan_monitor;
import urt.driver.bk7258.wlan_sta;
import urt.driver.bk7258.wpan : wifi_uses_radio;
import urt.driver.vendor_tasks : service_tasks, task_create, tasks_due;
import urt.driver.wifi;
import urt.log : log_error;
import urt.time : MonoTime;

nothrow @nogc:

enum uint num_wifi = 1;
enum bool wifi_supports_apsta = true;
enum bool wifi_has_four_address = true;
enum ubyte wifi_max_aps = max_aps;
enum ubyte wifi_max_ap_clients = max_clients;
enum ubyte wifi_default_ap_clients = max_clients;

ubyte wifi_hw_supported_bands(ubyte port) pure
    => 1 << WifiBand._2_4ghz | has_5ghz << WifiBand._5ghz;

bool wifi_hw_open(ubyte port, ref const WifiConfig config)
{
    if (port || opened || config.tx_power || config.country != [0, 0] ||
        !channel_usable(config.channel, config.band) || !start_radio())
        return false;
    home_channel = config.channel;
    fixed_band = config.band;
    monitor_tune(config.channel ? config.channel : config.band == WifiBand._5ghz ? 36 : 1);
    opened = true;
    take_drops();
    take_raw_drops();
    return true;
}

bool wifi_hw_starting(ubyte port)
    => !port && opened && startup == Startup.pending;

/// Lasts until a reboot.
bool wifi_hw_failed(ubyte port)
    => !port && opened && startup == Startup.failed;

bool wifi_hw_stop(ubyte port)
{
    if (port || !opened)
        return true;
    wifi_hw_scan_stop(port);
    set_modes(false, false);
    set_rx(null, null);
    rx = null;
    monitor_set(null);
    signal();
    return startup != Startup.pending && !ap_busy() && !sta_busy() && !scan_busy() && !monitor_busy();
}

void wifi_hw_close(ubyte port)
{
    if (port || !opened)
        return;
    event_handler = null;
    wifi_hw_stop(port);
    opened = false;
    events_used = 0;
    // Tasks that this radio was running are now up to the others.
    wake_radios();
}

bool wifi_hw_set_mode(ubyte port, WifiMode mode)
{
    if (port || !opened || startup == Startup.failed)
        return false;
    immutable sta = mode == WifiMode.sta || mode == WifiMode.apsta;
    if (sta && ap_pair_active())
        return false;
    set_modes(sta, mode == WifiMode.ap || mode == WifiMode.apsta);
    signal();
    return true;
}

void wifi_hw_set_ready_callback(WifiReadyCallback cb)
{
    ready = cb;
    set_wake(Radio.wifi, cb);
    if (opened)
        set_rx(rx, ready);
    // Bluetooth may have started the radio, and a monitor has no event to begin the service with.
    if (startup == Startup.pending || startup == Startup.done || events_used)
        signal();
}

void wifi_hw_set_event_callback(ubyte port, WifiEventCallback cb)
{
    if (!port && opened && event_handler != cb)
    {
        events_used = 0;
        if (event_handler)
            wifi_hw_scan_stop(port);
        event_handler = cb;
    }
}

void wifi_hw_set_rx_callback(ubyte port, WifiRxCallback cb)
{
    if (port || !opened)
        return;
    rx = cb;
    set_rx(rx, ready);
}

bool wifi_hw_service(ubyte port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    servicing = true;
    scope(exit) servicing = false;
    if (startup == Startup.done)
        monitor_service();
    const ran = service_tasks();
    while (events_used && budget)
    {
        // Copy the payload, which must outlive a callback that closes the radio.
        const item = events[first];
        first = (first + 1) % events.length;
        --events_used;
        --budget;
        auto info = WifiStaDisconnectInfo(item.code, item.reason);
        event_handler(Wifi(0), item.event, item.event == WifiEvent.sta_disconnected ? cast(const(void)*)&info :
            item.event == WifiEvent.ap_started || item.event == WifiEvent.ap_stopped ? cast(const(void)*)&item.vif : item.peer ? item.mac.ptr : null);
    }
    // Keep completion out of the event ring so cancellation can retract it even after the worker exits.
    if (budget && scan_pending())
    {
        --budget;
        const event = take_scan_event();
        if (event_handler)
            event_handler(Wifi(0), event, null);
    }
    const more = events_used || scan_pending() || (opened && deliver_rx(budget)) || (opened && deliver_raw(budget));
    // What one task did may be what another waits for.
    return more || (opened && ran);
}

MonoTime wifi_hw_service_deadline(ubyte port)
    => !port && opened ? tasks_due() : MonoTime.init;

bool wifi_hw_tx(ubyte port, WifiVif vif, const(ubyte)[] frame)
    => !port && opened && send(vif, frame);

bool wifi_hw_get_mac(ubyte port, WifiVif vif, ref ubyte[6] mac)
{
    if (port || !opened)
        return false;
    mac = mac_address(vif);
    return true;
}

uint wifi_hw_take_rx_drops(ubyte port)
    => port ? 0 : take_drops();

uint wifi_hw_take_event_drops(ubyte port)
{
    const drops = event_drops;
    event_drops = 0;
    return drops;
}

const(char)[] wifi_hw_sta_status_message(ubyte port)
    => diagnostic;

bool wifi_hw_sta_configure(ubyte port, ref const WifiStaConfig cfg)
    => !port && opened && want_sta && startup == Startup.done && sta_configure(cfg);

bool wifi_hw_sta_connect(ubyte port)
{
    if (port || !opened || !want_sta || startup != Startup.done || scan_busy() || scan_pending() ||
        !sta_connect(&sta_notice))
        return false;
    // The station will replace the firmware's result list.
    request = Request.idle;
    signal();
    return true;
}

bool wifi_hw_sta_disconnect(ubyte port)
{
    if (port || !opened || !want_sta)
        return false;
    sta_end();
    signal();
    return true;
}

bool wifi_hw_ap_configure(ubyte port, WifiVif vif, ref const WifiApConfig cfg)
{
    if (port || !opened || !want_ap || vif == WifiVif.sta || (vif != WifiVif.ap && want_sta) || startup != Startup.done)
        return false;
    WifiApConfig c = cfg;
    if (!c.channel)
        c.channel = ap_shared_channel() ? ap_shared_channel() : home_channel ? home_channel : fixed_band == WifiBand._5ghz ? 36 : 1;
    if (!channel_usable(c.channel, fixed_band))
        return false;
    if (!ap_start(vif, c, &enqueue_ap))
        return false;
    signal();
    return true;
}

bool wifi_hw_ap_stop(ubyte port, WifiVif vif)
{
    if (port || !opened || vif == WifiVif.sta)
        return false;
    if (!ap_stop(vif))
        enqueue_ap(WifiEvent.ap_stopped, vif, null);
    signal();
    return true;
}

bool wifi_hw_ap_set_max_clients(ubyte port, ubyte count)
    => false;

size_t wifi_hw_ap_get_clients(ubyte port, WifiStaInfo[] clients)
    => port || !opened ? 0 : ap_clients(clients);

/// Works with a network joined, but not while joining one.
bool wifi_hw_scan_start(ubyte port, ref const WifiScanConfig cfg)
{
    if (port || !opened || startup != Startup.done || scan_busy() || scan_pending() || !scan_available() ||
        sta_joining() || cfg.ssid.length > 32 ||
        cfg.bssid != (ubyte[6]).init || !channel_usable(cfg.channel, cfg.band) || cfg.passive || cfg.dwell_ms)
        return false;
    sought_length = cfg.ssid.length;
    sought[0 .. sought_length] = cfg.ssid;
    sought_channel = cfg.channel;
    sought_band = cfg.band;
    request = Request.active;
    if (!task_create(&bk7258_scan_task, "wlan-scan", 4096, null, 1))
    {
        request = Request.idle;
        return false;
    }
    signal();
    return true;
}

/// The radio finishes the scan, and nobody hears of it.
void wifi_hw_scan_stop(ubyte port)
{
    if (!port && opened)
        request = scan_busy() ? Request.cancelled : Request.idle;
}

size_t wifi_hw_scan_get_results(ubyte port, WifiScanResult[] results)
{
    size_t used;
    if (port || !opened || request != Request.results)
        return 0;
    each_network((ref const Network n) {
        const name = n.name;
        if (used == results.length || (sought_length && name != sought[0 .. sought_length]) ||
            (sought_band != WifiBand.any && sought_band != band_of(n.channel)))
            return;
        auto r = &results[used++];
        *r = WifiScanResult.init;
        r.bssid = n.address[0 .. 6];
        r.channel = n.channel;
        r.rssi = cast(byte)n.rssi;
        r.auth = network_auth(n.capabilities, n.elements);
        r.band = band_of(n.channel);
        r.ssid_len = cast(ubyte)name.length;
        r.ssid_buf[0 .. name.length] = name;
    });
    return used;
}

bool wifi_hw_raw_tx(ubyte port, const(ubyte)[] frame)
    => false;

void wifi_hw_set_raw_rx_callback(ubyte port, WifiRawRxCallback cb)
{
    if (port || !opened)
        return;
    monitor_set(cb);
    signal();
}

uint wifi_hw_take_raw_rx_drops(ubyte port)
    => port ? 0 : take_raw_drops();

/// For the monitor. Networks choose their own channel.
bool wifi_hw_set_channel(ubyte port, ubyte channel)
{
    if (port || !opened || want_sta || want_ap || !channel || !channel_usable(channel, fixed_band))
        return false;
    monitor_tune(channel);
    signal();
    return true;
}

ubyte wifi_hw_get_channel(ubyte port)
    => port || !opened ? 0 : sta_channel() ? sta_channel() : ap_channel() ? ap_channel() : monitor_channel();

byte wifi_hw_get_rssi(ubyte port)
    => port || !opened ? 0 : sta_rssi();

bool wifi_hw_get_sta_link_info(ubyte port, ref WifiStaLinkInfo info)
{
    const bssid = port || !opened ? null : sta_bssid();
    if (!bssid.length)
        return false;
    info = WifiStaLinkInfo.init;
    info.bssid = bssid[0 .. 6];
    info.rssi = sta_rssi();
    info.band = band_of(sta_channel());
    info.bandwidth = WifiBandwidth.bw_20mhz;
    info.nss = 1;
    return true;
}

bool wifi_hw_get_capability(ubyte port, WifiBand band, ref WifiCapability caps)
{
    if (port || !opened || (band != WifiBand._2_4ghz && !(has_5ghz && band == WifiBand._5ghz)))
        return false;
    caps = WifiCapability(band, WifiPhyMode.ax, WifiBandwidth.bw_20mhz, 1);
    return true;
}

bool wifi_hw_set_tx_power(ubyte port, byte power)
    => false;


package:

/// Asks the main loop to call wifi_hw_service soon. Usable in an interrupt.
void signal()
{
    if (ready)
        ready();
}

// The Bluetooth controller needs the calibrated radio too.

bool radio_started()
    => startup == Startup.done;
bool radio_failed()
    => startup == Startup.failed;
bool radio_idle()
    => !ap_busy() && !sta_busy() && !monitor_busy();

bool scan_busy()
    => request == Request.active || request == Request.cancelled;

/// Begins to start the radio, or returns false once that has failed.
bool start_radio()
{
    if (startup == Startup.idle && task_create(&bk7258_start_task, "wlan-start", 8192, null, 1))
        startup = Startup.pending;
    return startup == Startup.pending || startup == Startup.done;
}


private:

enum Startup : ubyte { idle, pending, done, failed }
enum Request : ubyte { idle, active, cancelled, complete, failed, results }

struct Event
{
    WifiEvent event;
    bool peer;
    WifiVif vif;
    ubyte[6] mac;
    uint code;
    string reason;
}

__gshared Startup startup;
__gshared ubyte sought_channel;
__gshared ubyte home_channel; // for an access point that asks for none
__gshared WifiBand fixed_band, sought_band;
__gshared bool opened, servicing, want_sta, want_ap;
__gshared Request request;
__gshared char[32] sought = 0;
__gshared size_t sought_length;
__gshared string diagnostic;
__gshared WifiReadyCallback ready;
__gshared WifiRxCallback rx;
__gshared WifiEventCallback event_handler;
__gshared Event[8] events;
__gshared uint first, events_used, event_drops;

extern(C) void bk7258_start_task(void*)
{
    startup = bk7258_wlan_init() == 0 ? Startup.done : Startup.failed;
    if (startup == Startup.failed)
    {
        diagnostic = "Radio did not start";
        log_error("wlan", diagnostic);
    }
    if (want_sta)
        enqueue(Event(startup == Startup.done ? WifiEvent.sta_started : WifiEvent.sta_start_failed));
}

extern(C) void bk7258_scan_task(void*)
{
    bool success;
    if (request == Request.active)
    {
        wifi_uses_radio(true);
        success = scan(sought[0 .. sought_length], sought_channel, sought_band);
        wifi_uses_radio(false);
    }
    finish_scan(success);
}

bool scan_pending()
    => request == Request.complete || request == Request.failed;

void finish_scan(bool success)
{
    if (request == Request.cancelled)
        request = Request.idle;
    else
    {
        request = success ? Request.complete : Request.failed;
        signal();
    }
}

WifiEvent take_scan_event()
{
    if (request == Request.complete)
    {
        request = Request.results;
        return WifiEvent.scan_done;
    }
    request = Request.idle;
    return WifiEvent.scan_failed;
}

void set_modes(bool sta, bool ap)
{
    if (sta != want_sta)
    {
        want_sta = sta;
        if (!sta)
            sta_end();
        if (startup == Startup.done || !sta)
            enqueue(Event(sta ? WifiEvent.sta_started : WifiEvent.sta_stopped));
    }
    if (ap != want_ap)
    {
        want_ap = ap;
        if (!ap)
            foreach (i; 0 .. max_aps)
                ap_stop(cast(WifiVif)(WifiVif.ap + i));
    }
}

void sta_notice(WifiEvent event, string reason, uint code)
{
    diagnostic = reason;
    enqueue(Event(event, false, WifiVif.sta, (ubyte[6]).init, code, reason));
}

void enqueue_ap(WifiEvent event, WifiVif vif, const(ubyte)[] peer)
{
    Event e = {event: event, peer: peer.length != 0, vif: vif};
    if (e.peer)
        e.mac = peer[0 .. 6];
    enqueue(e);
}

void enqueue(Event event)
{
    if (!event_handler)
        return;
    if (events_used == events.length)
    {
        // Clients come and go at will, and only inform the user. Never lose a link change to them.
        if (event.peer)
            return;
        first = (first + 1) % events.length;
        --events_used;
        ++event_drops;
    }
    events[(first + events_used) % events.length] = event;
    if (++events_used == 1)
        signal();
}

unittest
{
    opened = true;
    request = Request.active;
    wifi_hw_scan_stop(0);
    assert(scan_busy());
    bk7258_scan_task(null);
    assert(!scan_busy() && !scan_pending());
    request = Request.active;
    finish_scan(false);
    assert(request == Request.failed && !wifi_hw_scan_get_results(0, null));
    assert(take_scan_event() == WifiEvent.scan_failed && request == Request.idle);
    request = Request.active;
    finish_scan(true);
    assert(request == Request.complete);
    wifi_hw_scan_stop(0);
    assert(!scan_pending() && !wifi_hw_scan_get_results(0, null));
    request = Request.active;
    finish_scan(true);
    assert(take_scan_event() == WifiEvent.scan_done && request == Request.results);
    wifi_hw_scan_stop(0);
    assert(request == Request.idle);
    opened = false;
}
