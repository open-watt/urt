/// AmebaD WLAN service: one station, one access point and raw capture, separately or together.
module urt.driver.ameba.wifi;

version (AmebaD)
    version = Service;
else version (unittest)
    version = Service;

version (Service):

import urt.driver.ameba.wlan_ap;
import urt.driver.ameba.wlan_control : stuck;
import urt.driver.ameba.wlan_glue : WlanEvent, wlan_event_handler;
import urt.driver.ameba.wlan_packets : deliver_rx, link_changed, set_rx, take_drops, wlan_tx;
import urt.driver.ameba.wlan_sta;
import urt.driver.ameba.wlan_station : start_wlan, wlan_netif;
import urt.driver.vendor_tasks : service_tasks, task_create, tasks_due;
import urt.driver.wifi;
import urt.log : log_error;
import urt.time : MonoTime;

version (AmebaD)
{
    import urt.driver.ameba.osdep : wake_radios;
    import urt.driver.ameba.wlan_monitor;
    import urt.driver.vendor_tasks : request_pass;
}
else
    import urt.driver.ameba.wlan_model;

nothrow @nogc:

enum uint num_wifi = 1;
enum bool wifi_supports_apsta = true;
enum bool wifi_supports_scan = false;

ubyte wifi_hw_supported_bands(ubyte port) pure
    => 1 << WifiBand._2_4ghz | 1 << WifiBand._5ghz;

bool wifi_hw_open(ubyte port, ref const WifiConfig config)
{
    if (port || opened || stuck || config.tx_power || config.country != [0, 0] || config.channel > 13 ||
        (config.channel && config.band == WifiBand._5ghz) || !start_radio())
        return false;
    home_channel = config.channel;
    band = config.band;
    sta_limit(band);
    opened = true;
    wlan_event_handler = &indication;
    take_drops();
    return true;
}

bool wifi_hw_starting(ubyte port)
    => !port && opened && startup == Startup.pending;

/// Nothing uses WLAN.
bool radio_idle()
    => !want_sta && !want_ap && !stuck && !monitor_busy();

bool radio_started()
    => startup == Startup.done;

bool radio_failed()
    => startup == Startup.failed;

/// Lasts until a reboot.
bool wifi_hw_failed(ubyte port)
    => !port && opened && (startup == Startup.failed || stuck);

bool wifi_hw_stop(ubyte port)
{
    if (port || !opened)
        return true;
    set_modes(false, false);
    set_rx(null, null);
    monitor_set(null);
    rx = null;
    signal();
    return startup != Startup.pending && !ap_busy() && !sta_busy() && !monitor_busy();
}

void wifi_hw_close(ubyte port)
{
    if (port || !opened)
        return;
    event_handler = null;
    wifi_hw_stop(port);
    opened = false;
    events_used = 0;
    // Tasks that this radio was running are now up to Bluetooth.
    version (AmebaD)
        wake_radios();
}

/// The access point works on 2.4 GHz only, and shares the station's channel.
bool wifi_hw_set_mode(ubyte port, WifiMode mode)
{
    const ap = mode == WifiMode.ap || mode == WifiMode.apsta;
    if (port || !opened || startup == Startup.failed || stuck || (ap && band == WifiBand._5ghz))
        return false;
    set_modes(mode == WifiMode.sta || mode == WifiMode.apsta, ap);
    signal();
    return true;
}

void wifi_hw_set_ready_callback(WifiReadyCallback cb)
{
    ready = cb;
    version (AmebaD)
        request_pass = &wake_radios;
    if (opened)
        set_rx(rx, ready);
    // Bluetooth may have started the radio already, and then nothing else asks for the first service.
    if (startup != Startup.idle)
        signal();
}

void wifi_hw_set_event_callback(ubyte port, WifiEventCallback cb)
{
    if (!port && opened && event_handler != cb)
    {
        events_used = 0;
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
    if (usable)
        monitor_service(!want_sta && !want_ap);
    const ran = service_tasks();
    sta_check();
    while (events_used && budget)
    {
        // Copy the payload, which must outlive a callback that closes the radio.
        const item = events[first];
        first = (first + 1) % events.length;
        --events_used;
        --budget;
        WifiStaDisconnectInfo info;
        event_handler(Wifi(0), item.event, item.event == WifiEvent.sta_disconnected ? cast(const(void)*)&info :
            item.peer ? item.mac.ptr : null);
    }
    const more = events_used || (opened && deliver_rx(budget)) || (opened && deliver_raw(budget));
    // What one task did may be what another waits for.
    return more || (opened && ran);
}

MonoTime wifi_hw_service_deadline(ubyte port)
    => !port && opened ? tasks_due() : MonoTime.init;

bool wifi_hw_tx(ubyte port, WifiVif vif, const(ubyte)[] frame)
{
    if (port || !opened)
        return false;
    sta_check();
    return wlan_tx(vif == WifiVif.ap, frame);
}

bool wifi_hw_get_mac(ubyte port, WifiVif vif, ref ubyte[6] mac)
{
    if (port || !opened || startup != Startup.done)
        return false;
    mac = wlan_netif[vif == WifiVif.ap].mac;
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
    => !port && opened && want_sta && usable && (cfg.band == WifiBand.any || cfg.band == band) && sta_configure(cfg);

bool wifi_hw_sta_connect(ubyte port)
{
    if (port || !opened || !want_sta || !usable || !sta_connect(&sta_notice))
        return false;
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

bool wifi_hw_ap_configure(ubyte port, ref const WifiApConfig cfg)
{
    if (port || !opened || !want_ap || !usable)
        return false;
    WifiApConfig c = cfg;
    if (sta_channel())
        c.channel = sta_channel(); // One radio, one channel.
    else if (!c.channel)
        c.channel = home_channel ? home_channel : 1;
    if (!ap_start(c, &ap_notice))
        return false;
    signal();
    return true;
}

bool wifi_hw_ap_set_max_clients(ubyte port, ubyte count)
    => false;
size_t wifi_hw_ap_get_clients(ubyte port, WifiStaInfo[] clients)
    => 0;
bool wifi_hw_scan_start(ubyte port, ref const WifiScanConfig cfg)
    => false;
void wifi_hw_scan_stop(ubyte port) {}
size_t wifi_hw_scan_get_results(ubyte port, WifiScanResult[] results)
    => 0;
bool wifi_hw_raw_tx(ubyte port, const(ubyte)[] frame)
    => !port && opened && usable && raw_tx(frame);

void wifi_hw_set_raw_rx_callback(ubyte port, WifiRawRxCallback cb)
{
    if (port || !opened)
        return;
    monitor_set(cb);
    signal();
}

uint wifi_hw_take_raw_rx_drops(ubyte port)
    => port ? 0 : take_raw_drops();

/// Only without a station or an access point, which choose the channel themselves.
bool wifi_hw_set_channel(ubyte port, ubyte channel)
{
    if (port || !opened || want_sta || want_ap || !channel || channel > 13)
        return false;
    home_channel = channel;
    monitor_tune(channel);
    signal();
    return true;
}

ubyte wifi_hw_get_channel(ubyte port)
    => port || !opened ? 0 : sta_channel() ? sta_channel() : ap_channel() ? ap_channel() :
        startup == Startup.done ? radio_channel() : 0;
byte wifi_hw_get_rssi(ubyte port)
    => 0;
bool wifi_hw_set_tx_power(ubyte port, byte power)
    => false;

/// Begins to start the radio's driver, which Bluetooth needs too, or returns false once that has failed.
bool start_radio()
{
    if (startup == Startup.idle && task_create(&start, "wlan-start", 8192, null, 6))
        startup = Startup.pending;
    return startup == Startup.pending || startup == Startup.done;
}

/// Asks the main loop to call wifi_hw_service soon. Usable in an interrupt.
package void signal()
{
    if (ready)
        ready();
}

private:

enum Startup : ubyte { idle, pending, done, failed }
struct Event
{
    WifiEvent event;
    bool peer;
    ubyte[6] mac;
}

__gshared Startup startup;
__gshared ubyte home_channel; // for an access point that asks for none
__gshared WifiBand band;
__gshared bool opened, servicing, want_sta, want_ap;
__gshared string diagnostic;
__gshared WifiReadyCallback ready;
__gshared WifiRxCallback rx;
__gshared WifiEventCallback event_handler;
__gshared Event[8] events;
__gshared uint first, events_used, event_drops;

bool usable()
    => startup == Startup.done && !stuck;

extern(C) void start(void*)
{
    diagnostic = start_wlan();
    startup = diagnostic is null ? Startup.done : Startup.failed;
    if (startup == Startup.failed)
        log_error("wlan", diagnostic);
    if (want_sta)
        enqueue(startup == Startup.done ? WifiEvent.sta_started : WifiEvent.sta_start_failed);
}

void set_modes(bool sta, bool ap)
{
    if (sta != want_sta)
    {
        want_sta = sta;
        if (!sta)
            sta_end();
        if (startup == Startup.done || !sta)
            enqueue(sta ? WifiEvent.sta_started : WifiEvent.sta_stopped);
    }
    if (ap != want_ap)
    {
        want_ap = ap;
        if (!ap)
            ap_stop();
        sta_limit(ap ? WifiBand._2_4ghz : band);
    }
}

// The driver does not name the interface, but each event belongs to only one of them.
void indication(WlanEvent event, const(ubyte)[] data, int flags)
{
    switch (event)
    {
        case WlanEvent.softap_start:
        case WlanEvent.softap_stop:
        case WlanEvent.station_assoc:
        case WlanEvent.station_disassoc:
            ap_indication(event, data);
            break;
        case WlanEvent.disconnect:
            // The station also watches its own link, so it cannot miss a loss here.
            if (ap_switching)
                break;
            goto default;
        default:
            sta_indication(event, data);
    }
    signal();
}

void sta_notice(WifiEvent event, string reason)
{
    diagnostic = reason;
    enqueue(event);
}

void ap_notice(WifiEvent event, const(ubyte)[] peer)
{
    enqueue(event, peer);
}

void enqueue(WifiEvent event, const(ubyte)[] peer = null)
{
    if (!event_handler)
        return;
    if (events_used == events.length)
    {
        // Peers come and go at will, and only inform the user. Never lose a link change to them.
        if (peer.length)
            return;
        first = (first + 1) % events.length;
        --events_used;
        ++event_drops;
    }
    auto item = &events[(first + events_used) % events.length];
    item.event = event;
    item.peer = peer.length != 0;
    if (item.peer)
        item.mac[] = peer[0 .. 6];
    if (++events_used == 1)
        signal();
}

version (AmebaD) {}
else version (unittest)
{
    /// As after a reboot.
    package void restart_service()
    {
        startup = Startup.idle;
        stuck = false;
    }
}
