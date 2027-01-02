module urt.driver.bl618.wifi;

version (BL618):

import urt.driver.bl618.wifi_probe : country_changing, country_set, radio_ready, set_radio_country, start_radio, start_radio_ap;
import urt.driver.bl618.wifi_rtos : earliest, Radio, radio_tasks_deadline, rtos_task_create, service_radio_tasks, set_wake, wake;
import urt.driver.four_address : announcement, FourAddress, is_announcement, Route, Uplink;
import urt.driver.vendor_tasks : task_sleep, wait_for;
import urt.driver.wifi;
import urt.mem.alloc : alloc, free;
import urt.time;

version (BL618Wpan)
    import urt.driver.bl618.wpan : begin_turns;

version (BL618WifiTrace)
    import urt.driver.bl618.wifi_trace : trace_checkpoint, trace_phase, trace_restore, TracePhase;

nothrow @nogc:

enum uint num_wifi = 1;
enum bool wifi_selects_country = true;
enum bool wifi_supports_apsta = true;
enum ubyte wifi_max_aps = 2;
enum bool wifi_has_four_address = true;

// A scan needs no mode, and what a mode started is still stopping after the mode has gone.
package bool wifi_in_use()
    => opened && (mode != WifiMode.none || wifi_changing());

private bool has_ap(WifiMode value) => value == WifiMode.ap || value == WifiMode.apsta;
private bool has_sta(WifiMode value) => value == WifiMode.sta || value == WifiMode.apsta;

bool wifi_hw_open(ubyte port, ref const WifiConfig config)
{
    if (opened || config.channel > 13 || config.tx_power != 0)
        return false;
    if (!start_radio())
        return false;

    country = config.country;
    startup = Startup.radio;
    began = getTime();
    channel = config.channel ? config.channel : 6;
    opened = true;
    bl618_set_frame_receiver(&receive_frame);
    return true;
}

bool wifi_hw_starting(ubyte port)
    => opened && (startup == Startup.radio || startup == Startup.country);

bool wifi_hw_failed(ubyte port)
    => opened && startup == Startup.failed;

bool wifi_hw_stop(ubyte port)
    => !opened || (wifi_hw_set_mode(port, WifiMode.none) && !wifi_changing());

void wifi_hw_close(ubyte port)
{
    if (!opened)
        return;
    const stopped = wifi_hw_stop(port);
    assert(stopped, "wifi_stop has to finish first");
    bl618_set_frame_receiver(null);
    opened = false;
    read_index = write_index;
    event_read = event_write;
    while (raw_read != raw_write)
        free(raw_frames[raw_read++ % raw_frames.length].data);
    raw_callback = null;
    rx_callback = null;
    event_callback = null;
}

bool wifi_hw_set_mode(ubyte port, WifiMode requested)
{
    if (requested == mode)
        return true;
    if (has_ap(mode) && !has_ap(requested))
        foreach (ref ap; aps)
            if ((ap.running || ap.starting) && !request_stop(ap))
                return false;
    if (has_sta(mode) && !has_sta(requested))
    {
        if (!wifi_hw_sta_disconnect(port))
            return false;
        enqueue(WifiEvent.sta_stopped);
    }
    const add_station = !has_sta(mode) && has_sta(requested);
    if (add_station && active(aps[1]))
    {
        request_stop(aps[1]);
        return false;
    }
    mode = requested;
    if (add_station)
        enqueue(WifiEvent.sta_started);
    version (BL618Wpan) begin_turns();
    wake(Radio.wifi);
    return true;
}

// The second access point uses the station's interface.
bool wifi_hw_ap_configure(ubyte port, WifiVif vif, ref const WifiApConfig config)
{
    auto ap = &aps[vif - WifiVif.ap];
    if (config.ssid.length == 0 || config.ssid.length >= ap.ssid.length || config.hidden ||
        config.channel > 13 || config.bandwidth != WifiBandwidth.bw_20mhz || active(*ap))
        return false;
    if (config.auth != WifiAuth.open && (config.auth != WifiAuth.wpa2_psk ||
        config.password.length < 8 || config.password.length >= ap.key.length))
        return false;
    if (config.max_clients != wifi_default_ap_clients || (vif == WifiVif.ap2 && has_sta(mode)))
        return false;

    ap.ssid[] = '\0';
    ap.ssid[0 .. config.ssid.length] = config.ssid;
    ap.key[] = '\0';
    if (config.auth == WifiAuth.wpa2_psk)
        ap.key[0 .. config.password.length] = config.password;
    if (sta_connected)
        channel = wifi_hw_get_channel(port);
    else if (config.channel && !active(aps[WifiVif.ap2 - vif]))
        channel = config.channel;

    ap.forwards = false;
    ap.starting = rtos_task_create(&start_ap, "ap-start".ptr, 0, 2048, ap, 10, null) == 0;
    return ap.starting;
}

bool wifi_hw_ap_stop(ubyte port, WifiVif vif)
{
    auto ap = &aps[vif - WifiVif.ap];
    if (active(*ap))
        return request_stop(*ap);
    enqueue(WifiEvent.ap_stopped, vif);
    return true;
}

bool wifi_hw_ap_set_max_clients(ubyte port, ubyte max_clients)
    => max_clients == wifi_default_ap_clients;

size_t wifi_hw_ap_get_clients(ubyte port, WifiStaInfo[] stations)
{
    size_t count;
    for (ubyte i; i < ap_client_slots && count < stations.length; ++i)
    {
        VendorStation station;
        if (wifi_mgmr_ap_sta_info_get(&station, i) == 0 && station.used)
            stations[count++] = WifiStaInfo(station.mac, 0);
    }
    return count;
}

bool wifi_hw_tx(ubyte port, WifiVif vif, const(ubyte)[] data)
{
    if (!(vif == WifiVif.sta ? sta_connected : aps[vif - WifiVif.ap].running) || data.length < 14 || data.length > ushort.max)
        return false;
    version (BL618WifiTrace)
        const previous = trace_checkpoint(0x0304);
    const sent = vif == WifiVif.sta ? sta_send(data) : ap_send(cast(ubyte)(vif - WifiVif.ap), data);
    version (BL618WifiTrace) trace_restore(previous);
    return sent;
}

void wifi_hw_set_rx_callback(ubyte port, WifiRxCallback callback) { rx_callback = callback; }
void wifi_hw_set_event_callback(ubyte port, WifiEventCallback callback) { event_callback = callback; }

void wifi_hw_set_ready_callback(WifiReadyCallback callback)
{
    set_wake(Radio.wifi, callback);
}

bool wifi_hw_get_mac(ubyte port, WifiVif vif, ref ubyte[6] mac)
    => (vif == WifiVif.ap ? wifi_mgmr_ap_mac_get(mac.ptr) : wifi_mgmr_sta_mac_get(mac.ptr)) == 0;

bool wifi_hw_set_channel(ubyte port, ubyte requested)
{
    if (requested > 13 || ((aps[0].running || aps[1].running) && requested != channel))
        return false;
    channel = requested ? requested : 6;
    return true;
}

ubyte wifi_hw_get_channel(ubyte port)
{
    int active;
    return sta_connected && wifi_mgmr_sta_channel_get(&active) == 0 && active > 0 && active <= 13
        ? cast(ubyte)active : channel;
}

bool wifi_hw_get_sta_link_info(ubyte port, ref WifiStaLinkInfo info)
{
    info = WifiStaLinkInfo.init;
    if (!sta_connected || wifi_mgmr_sta_get_bssid(info.bssid.ptr) != 0)
        return false;
    info.rssi = wifi_hw_get_rssi(port);
    info.band = WifiBand._2_4ghz;
    return true;
}
// TEST ONLY: 3 switches the flash clock; 2 and 3 print it
bool wifi_hw_set_tx_power(ubyte port, byte power)
{
    import core.volatile : volatileLoad;
    import urt.driver.bl_common.flash : flash_clock_80m;
    import urt.driver.bl_common.uart : uart0_hw_puts;
    if (power == 3)
    {
        import urt.driver.irq : irq_critical;
        auto guard = irq_critical();
        flash_clock_80m();
    }
    if (power == 2 || power == 3)
    {
        const v = volatileLoad(cast(uint*)0x2000_0170);
        char[14] line = "CLK 00000000\r\n";
        foreach (d; 0 .. 8)
            line[11 - d] = "0123456789abcdef"[v >> d * 4 & 15];
        uart0_hw_puts(line[]);
        return true;
    }
    return power == 0;
}

bool wifi_hw_get_capability(ubyte port, WifiBand band, ref WifiCapability caps)
{
    if (band != WifiBand._2_4ghz)
        return false;
    caps = WifiCapability(band, WifiPhyMode.ax, WifiBandwidth.bw_20mhz, 1);
    return true;
}

bool wifi_hw_service(ubyte port, size_t budget)
{
    version (BL618WifiTrace)
        const previous = trace_checkpoint(0x0301);
    service_radio_tasks();
    if (wifi_hw_starting(port))
        carry_on_starting();
    if (opened && !tuning && monitored_channel != wanted_monitor_channel())
        tuning = rtos_task_create(&tune_monitor, "monitor".ptr, 0, 1536, null, 10, null) == 0;
    if (announcements && sta_connected && getTime() >= announce_at)
        announce();
    while (opened && budget && event_read != event_write)
    {
        const event = events[event_read++ % events.length];
        version (BL618WifiTrace) trace_checkpoint(0x0302);
        if (event_callback)
            event_callback(Wifi(port), event.type, event.vif == WifiVif.sta ? null : &event.vif);
        --budget;
    }
    while (opened && budget && read_index != write_index)
    {
        auto frame = &frames[read_index++ % frames.length];
        version (BL618WifiTrace) trace_checkpoint(0x0303);
        if ((frame.vif == WifiVif.sta ? sta_receive(*frame) : ap_receive(cast(ubyte)(frame.vif - WifiVif.ap), *frame)) && rx_callback)
            rx_callback(Wifi(port), frame.vif, frame.bytes[0 .. frame.length]);
        --budget;
    }
    while (raw_read != raw_write && budget)
    {
        auto frame = raw_frames[raw_read++ % raw_frames.length];
        scope(exit) free(frame.data);
        if (raw_callback)
            raw_callback(Wifi(port), frame.data, frame.rssi, frame.channel);
        --budget;
    }
    version (BL618WifiTrace) trace_restore(previous);
    return opened && (event_read != event_write || read_index != write_index || raw_read != raw_write);
}

MonoTime wifi_hw_service_deadline(ubyte port)
{
    if (!opened)
        return MonoTime.init;
    auto next = radio_tasks_deadline();
    if (wifi_hw_starting(port))
        next = earliest(next, began + start_limit);
    if (announcements && sta_connected)
        next = earliest(next, announce_at);
    return next;
}

uint wifi_hw_take_rx_drops(ubyte port)
{
    const result = rx_drops;
    rx_drops = 0;
    return result;
}

uint wifi_hw_take_raw_rx_drops(ubyte port)
{
    const result = raw_drops;
    raw_drops = 0;
    return result;
}

uint wifi_hw_take_event_drops(ubyte port)
{
    const result = event_drops;
    event_drops = 0;
    return result;
}

void wifi_vendor_event(int code)
{
    WifiEvent event;
    switch (code)
    {
        case 4:
            if (!has_sta(mode) || !sta_requested)
                return;
            wifi_hw_get_mac(0, WifiVif.sta, sta_mac);
            sta_connected = true;
            uplink = Uplink.init;
            announcements = four_address ? 4 : 0;
            announce_at = getTime();
            event = WifiEvent.sta_connected;
            break;
        case 5:
            version (BL618WifiTrace)
            {
                import urt.driver.bl618.wifi_probe : trace_number;
                ushort status, reason;
                if (!bl618_sta_failure(&status, &reason))
                {
                    trace_number("BL618 STA status ", status);
                    trace_number("BL618 STA reason ", reason);
                }
            }
            sta_connected = false;
            if (!sta_requested)
                return;
            sta_requested = false;
            event = WifiEvent.sta_disconnected;
            break;
        case 9:
            version (BL618WifiTrace)
            {
                if (survey_running)
                {
                    import urt.driver.bl618.wifi_probe : trace_number;
                    survey_running = false;
                    scan_busy = false;
                    uint seen;
                    wifi_mgmr_scan_ap_all(&seen, null, &survey_item);
                    trace_number("BL618 STA scan AP count ", seen);
                    if (sta_requested && rtos_task_create(&connect_sta, "sta-join".ptr, 0, 2048, null, 10, null))
                        wifi_vendor_event(5);
                    return;
                }
            }
            scan_busy = false;
            if (!scan_pending)
                return;
            scan_pending = false;
            event = WifiEvent.scan_done;
            break;
        case 11:
            version (BL618WifiTrace) trace_phase(TracePhase.ap_started);
            ap_changed(aps[0], true);
            return;
        case 12:
            version (BL618WifiTrace) trace_phase(TracePhase.ap_stopped);
            ap_changed(aps[0], false);
            return;
        default:
            return;
    }
    enqueue(event);
    follow_station();
}

private bool active(ref const AccessPoint ap) => ap.running || ap.starting || ap.stopping;
private bool aps_changing() => aps[0].starting || aps[0].stopping || aps[1].starting || aps[1].stopping;

/// Whether the library is in the middle of something, even if it is waiting and looks idle.
package bool wifi_changing()
    => aps_changing() || (sta_requested && !sta_connected) || disconnecting || scan_busy || tuning || monitored_channel || country_changing();

private void ap_changed(ref AccessPoint ap, bool running)
{
    const vif = &ap == &aps[0] ? WifiVif.ap : WifiVif.ap2;
    if (running)
        wifi_hw_get_mac(0, vif, ap.mac);
    ap.running = running;
    ap.starting = false;
    for (uint i = read_index; i != write_index; ++i)
        if (frames[i % frames.length].vif == vif)
            frames[i % frames.length].station = clients.host;
    if (!running)
        clients.close(cast(ubyte)(vif - WifiVif.ap));
    enqueue(running ? WifiEvent.ap_started : WifiEvent.ap_stopped, vif);
    follow_station();
}

// The AP lifecycle starts it on the station's channel after the stopped event.
private void follow_station()
{
    if (sta_connected && aps[0].running && has_ap(mode) && channel != wifi_hw_get_channel(0))
        request_stop(aps[0]);
}

private void enqueue(WifiEvent type, WifiVif vif = WifiVif.sta)
{
    if (!opened)
        return;
    if (event_write - event_read == events.length)
        ++event_drops;
    else
        events[event_write++ % events.length] = Event(type, vif);
    wake(Radio.wifi);
}

bool wifi_hw_sta_configure(ubyte port, ref const WifiStaConfig config)
{
    if (!has_sta(mode) || sta_requested || !config.ssid.length || config.ssid.length > 32 ||
        config.password.length > 64 || (config.band != WifiBand.any && config.band != WifiBand._2_4ghz))
        return false;
    station = StationParams.init;
    station.ssid[0 .. config.ssid.length] = config.ssid;
    station.ssid_len = cast(ubyte)config.ssid.length;
    station.key[0 .. config.password.length] = config.password;
    station.key_len = cast(ubyte)config.password.length;
    if (config.bssid != (ubyte[6]).init)
    {
        enum hex = "0123456789abcdef";
        foreach (i, octet; config.bssid)
        {
            if (i) station.bssid[3 * i - 1] = ':';
            station.bssid[3 * i] = hex[octet >> 4];
            station.bssid[3 * i + 1] = hex[octet & 15];
        }
    }
    station.pmf = config.pmf_required ? 2 : 1;
    four_address = config.four_address;

    return true;
}

bool wifi_hw_sta_connect(ubyte port)
{
    if (!has_sta(mode) || !station.ssid_len || sta_requested || disconnecting)
        return false;
    sta_requested = true;
    if (rtos_task_create(&connect_sta, "sta-join".ptr, 0, 2048, null, 10, null) == 0)
        return true;
    sta_requested = false;
    return false;
}

bool wifi_hw_sta_disconnect(ubyte port)
{
    if (!sta_requested)
        return true;
    if (rtos_task_create(&disconnect_sta, "sta-leave".ptr, 0, 2048, null, 10, null) != 0)
        return false;
    disconnecting = true;
    sta_requested = false;
    sta_connected = false;
    return true;
}

const(char)[] wifi_hw_sta_status_message(ubyte port) => null;

byte wifi_hw_get_rssi(ubyte port)
{
    int rssi;
    return sta_connected && wifi_mgmr_sta_rssi_get(&rssi) == 0 ? cast(byte)rssi : 0;
}

bool wifi_hw_scan_start(ubyte port, ref const WifiScanConfig config)
{
    if (!opened || mode == WifiMode.monitor || scan_busy || config.passive || config.ssid.length > 32 || config.channel > 13 ||
        (config.band != WifiBand.any && config.band != WifiBand._2_4ghz))
        return false;
    scan = ScanParams.init;
    scan.ssid[0 .. config.ssid.length] = config.ssid;
    scan.length = cast(ubyte)config.ssid.length;
    scan.bssid = config.bssid;
    scan.filter_bssid = scan.bssid != (ubyte[6]).init;
    scan.channels[0] = config.channel;
    scan.count = config.channel != 0;
    scan.duration = config.dwell_ms;
    scan_pending = scan_busy = true;
    if (rtos_task_create(&start_scan, "sta-scan".ptr, 0, 2048, null, 10, null) == 0)
    {
        version (BL618Wpan) begin_turns();
        return true;
    }
    scan_pending = scan_busy = false;
    return false;
}

void wifi_hw_scan_stop(ubyte port) { scan_pending = false; }

size_t wifi_hw_scan_get_results(ubyte port, WifiScanResult[] results)
{
    ScanOutput output = ScanOutput(results);
    wifi_mgmr_scan_ap_all(&output, null, &scan_item);
    return output.used;
}
bool wifi_hw_raw_tx(ubyte port, const(ubyte)[] frame) => false;

/// Frames are captured in monitor mode only, since the library turns its station interface over to it.
void wifi_hw_set_raw_rx_callback(ubyte port, WifiRawRxCallback callback)
{
    raw_callback = callback;
    wake(Radio.wifi);
}

private:

struct Frame
{
    ubyte[1518] bytes;
    ushort length;
    WifiVif vif;
    ubyte station;
    bool four_address;
    ubyte[6] client;
}

struct RawFrame
{
    ubyte[] data;
    byte rssi;
    ubyte channel;
}

struct VendorStation
{
    ubyte index;
    ubyte used;
    ubyte[6] mac;
    ushort aid;
}

enum ubyte ap_client_slots = 8;
enum ubyte radio_stations = 4;
__gshared FourAddress!radio_stations clients;
__gshared Uplink uplink;
__gshared bool four_address;
__gshared ubyte[6] uplink_mac;
__gshared ubyte announcements;
__gshared MonoTime announce_at;
__gshared Frame[4] frames;
__gshared Event[8] events;
__gshared uint read_index, write_index, event_read, event_write, rx_drops, event_drops;
__gshared WifiRxCallback rx_callback;
__gshared WifiEventCallback event_callback;
__gshared WifiRawRxCallback raw_callback;
__gshared RawFrame[8] raw_frames;
__gshared uint raw_read, raw_write, raw_drops;
__gshared ubyte monitored_channel;
__gshared bool tuning;
__gshared WifiMode mode;
__gshared bool opened, changing_ap;
__gshared ubyte channel;
__gshared AccessPoint[wifi_max_aps] aps;
__gshared ManagementCallback management_received;

enum Startup : ubyte
{
    radio,      // waiting for the firmware
    country,
    done,
    failed,
}

enum start_limit = 4.seconds;
__gshared Startup startup;
__gshared MonoTime began;
__gshared ubyte[2] country;

void carry_on_starting()
{
    if (radio_ready() && !country_changing())
    {
        if (startup == Startup.radio)
            startup = set_radio_country(country) ? Startup.country : Startup.failed;
        if (startup == Startup.country && !country_changing())
            startup = country_set() ? Startup.done : Startup.failed;
    }
    if (wifi_hw_starting(0) && getTime() - began >= start_limit)
        startup = Startup.failed;
}

ubyte wanted_monitor_channel()
    => mode == WifiMode.monitor && raw_callback && !active(aps[0]) && !active(aps[1]) && !disconnecting && !scan_busy
        ? channel : 0;

extern(C) void tune_monitor(void*)
{
    enum int retry_ms = 1000;
    const wanted = wanted_monitor_channel();
    const frequency = cast(ushort)(2407 + 5 * wanted);
    auto capture = Capture("wl0".ptr, 0, frequency, frequency, 0, &receive_raw, null);
    // A stopped access point stays registered, and the library won't capture beside it.
    if (wanted)
        fhost_set_vif_type(cntrl_link, ap_interface, InterfaceType.unused, false);
    if ((wanted ? wifi_mgmr_sniffer_enable(capture) : wifi_mgmr_sniffer_disable(capture)) == 0)
        monitored_channel = wanted;
    else
        task_sleep(retry_ms);
    tuning = false;
}

// The station interface is ours again once the capture has stopped. A refused stop is retried from
// wifi_hw_service, so a caller that gives up here can succeed later.
bool await_monitor_stop()
    => wait_for(3000, () => !tuning && !monitored_channel);

extern(C) void receive_raw(const(RawInfo)* info, void*)
{
    enum uint receive_buffer = 1524;
    if (!raw_callback || !info.payload || info.length < 10)
        return;
    const length = info.length < receive_buffer ? info.length : receive_buffer;
    ubyte[] copy = raw_write - raw_read < raw_frames.length ? cast(ubyte[])alloc(length) : null;
    if (!copy.ptr)
    {
        ++raw_drops;
        return;
    }
    copy[] = info.payload[0 .. length];
    raw_frames[raw_write++ % raw_frames.length] = RawFrame(copy, info.rssi, cast(ubyte)((info.frequency - 2407) / 5));
    wake(Radio.wifi);
}

// The library's control link takes one caller at a time.
void lock_ap_control()
{
    wait_for(-1, () => !changing_ap);
    changing_ap = true;
}

extern(C) void start_ap(void* context)
{
    auto ap = cast(AccessPoint*)context;
    lock_ap_control();
    scope(exit) changing_ap = false;
    wait_for(-1, () => !disconnecting);
    const second = ap == &aps[1];
    if (!await_monitor_stop() || !opened || !has_ap(mode) || (second ? start_second_ap(*ap) :
        start_radio_ap(ap.ssid.ptr, ap.key[0] ? ap.key.ptr : null, ap.key[0] ? "WPA2".ptr : null, channel)) != 0)
        ap_changed(*ap, false);
}

// The vendor's manager runs one access point, so this one goes to the layer below it.
int start_second_ap(ref const AccessPoint ap)
{
    enum { open = 1, wpa2 = 8 }
    const frequency = cast(ushort)(2407 + 5 * channel);
    auto settings = ApSettings(primary: frequency, center: frequency, akm: ap.key[0] ? wpa2 : open);
    while (ap.ssid[settings.ssid_length])
        ++settings.ssid_length;
    settings.ssid = ap.ssid;
    settings.key[0 .. ap.key.length] = ap.key[];
    if (fhost_set_vif_type(cntrl_link, station_interface, InterfaceType.access_point, false) != 0)
        return -1;
    if (fhost_ap_cfg(station_interface, &settings, null) == 0)
    {
        wait_for(3000, () => !ap.starting);
        if (ap.running)
            return 0;
    }
    fhost_set_vif_type(cntrl_link, station_interface, InterfaceType.station, false);
    return -1;
}

// The library's supplicant makes interface 0 a station again when it attaches, and only the reply to its
// start command says whether an access point is on air there. Nor does it forget a client that moves to our
// other access point, and the radio can't tell two records of one address apart.
extern(C) int __wrap_fhost_cntrl_cfgrwnx_cmd_send(InterfaceCommand* command, CommandReply* reply)
{
    enum { set_type = 0x001A_0010, start_ap = 0x0022_0044, add_client = 0x002A_0090, remove_client = 0x002C_0010, removed = 0x002D_000C }
    const second = aps[1].starting && command.vif == station_interface;
    if (second && command.id == set_type)
        command.type = InterfaceType.access_point;
    if (command.id == add_client)
    {
        auto leave = InterfaceCommand(reply_queue: command.reply_queue, id: remove_client, vif: command.vif ^ 1, client: command.client);
        auto left = CommandReply(command.reply_queue, removed);
        __real_fhost_cntrl_cfgrwnx_cmd_send(&leave, &left);
        foreach (ubyte i; 0 .. radio_stations)
        {
            const known = clients.address(i);
            if (known && *known == command.client[0 .. 6])
                clients.leave(i);
        }
        for (uint i = read_index; i != write_index; ++i)
        {
            auto frame = &frames[i % frames.length];
            if (frame.client == command.client[0 .. 6])
                frame.station = clients.host;
        }
    }
    const result = __real_fhost_cntrl_cfgrwnx_cmd_send(command, reply);
    if (second && command.id == start_ap && result == 0 && reply.status == 0)
        ap_changed(aps[1], true);
    return result;
}

extern(C) void __wrap_fhost_rx_set_mgmt_cb(void* context, ManagementCallback callback)
{
    management_received = callback;
    __real_fhost_rx_set_mgmt_cb(context, callback ? &route_management : null);
}

// The library gives a known client's frame to the access point it was on, whichever one it was sent to.
extern(C) void route_management(ManagementFrame* frame, void* context)
{
    foreach (ref ap; aps)
    {
        if (ap.running && frame.data[4 .. 10] == ap.mac[])
            frame.vif = &ap == &aps[0] ? ap_interface : station_interface;
    }
    management_received(frame, context);
}

bool request_stop(ref AccessPoint ap)
{
    if (!ap.stopping)
        ap.stopping = rtos_task_create(&stop_ap, "ap-stop".ptr, 0, 1536, &ap, 10, null) == 0;
    return ap.stopping;
}

extern(C) void stop_ap(void* context)
{
    auto ap = cast(AccessPoint*)context;
    wait_for(-1, () => !ap.starting);
    while (!try_stop(*ap))
        task_sleep(1000);
    ap.stopping = false;
    if (ap.running)
        ap_changed(*ap, false);
}

bool try_stop(ref const AccessPoint ap)
{
    lock_ap_control();
    scope(exit) changing_ap = false;
    return (&ap == &aps[0] ? wifi_mgmr_ap_stop() :
        fhost_set_vif_type(cntrl_link, station_interface, InterfaceType.station, false)) == 0;
}

// The library marks an interface's beacon window open and counts the open windows. A main loop that stalls
// past a beacon opens the same window again, which counts it twice but closes it once, and scans then wait
// forever for the count to reach zero.
extern(C) bool __wrap_chan_tbtt_start(void* vif, uint time)
{
    enum { window_flags = 85, window_open = 2, open_windows = 92 }
    const reopened = (cast(ubyte*)vif)[window_flags] & window_open;
    const count = chan_env[open_windows];
    const result = __real_chan_tbtt_start(vif, time);
    if (reopened && chan_env[open_windows] > count)
        chan_env[open_windows] = count;
    return result;
}

extern(C) bool receive_frame(const(ubyte)* address, const(void)* packet, ushort length, ubyte station, bool four_address)
{
    WifiVif vif;
    if (sta_connected && address[0 .. 6] == sta_mac[])
        vif = WifiVif.sta;
    else if (aps[0].running && address[0 .. 6] == aps[0].mac[])
        vif = WifiVif.ap;
    else if (aps[1].running && address[0 .. 6] == aps[1].mac[])
        vif = WifiVif.ap2;
    else
        return false;
    if (!opened)
        return false;
    if (length > Frame.bytes.length || write_index - read_index == frames.length)
    {
        ++rx_drops;
        return false;
    }
    auto frame = &frames[write_index % frames.length];
    if (pbuf_copy_partial(packet, frame.bytes.ptr, length, 0) != length)
        return false;
    frame.vif = vif;
    frame.length = length;
    const client = vif == WifiVif.sta ? null : bl618_client(address, station);
    if (!client && vif != WifiVif.sta)
        return false;
    frame.station = station;
    if (client)
        frame.client = client[0 .. 6];
    frame.four_address = four_address;
    ++write_index;
    wake(Radio.wifi);
    return true;
}

bool sta_send(const(ubyte)[] data)
{
    if (four_address && data[0] & 1)
        uplink.sent(data[6 .. 12], now_ms());
    const bridged = uplink.bridges || (four_address && data[6 .. 12] != sta_mac[]);
    return bl618_send_ethernet(sta_mac.ptr, data.ptr, cast(ushort)data.length, bridged ? data.ptr : null) == 0;
}

// Returns whether to pass the frame on.
bool sta_receive(ref const Frame frame)
{
    if (!four_address)
        return true;
    const data = frame.bytes[0 .. frame.length];
    if (frame.four_address)
    {
        uplink.bridges = true;
        if (data[0 .. 6] == sta_mac[] && data[6 .. 12] == uplink_mac[] && is_announcement(data, true))
        {
            uplink.repeats = true;
            announcements = 0;
            return false;
        }
    }
    if (!(data[0] & 1))
        return true;
    return (frame.four_address || !uplink.spare(data[6 .. 12], now_ms())) && !uplink.copied(data, frame.four_address, now_ms());
}

bool ap_send(ubyte slot, const(ubyte)[] data)
{
    if (!aps[slot].forwards)
        return bl618_send_ethernet(aps[slot].mac.ptr, data.ptr, cast(ushort)data.length, null) == 0;
    update_clients(slot);
    clients.learn(slot, clients.host, data[6 .. 12]);
    return forward(slot, clients.route(slot, clients.host, data[0 .. 6]), clients.host, data);
}

bool forward(ubyte slot, Route route, ubyte from, const(ubyte)[] data)
{
    bool sent = route.air && bl618_send_ethernet(aps[slot].mac.ptr, data.ptr, cast(ushort)data.length, null) == 0;
    if (route.has_copies)
        foreach (ubyte client; 0 .. radio_stations)
            if (clients.sends(route, slot, from, client))
                sent |= bl618_send_ethernet(aps[slot].mac.ptr, data.ptr, cast(ushort)data.length, clients.address(client).ptr) == 0;
    return sent;
}

// Once a client bridges, the radio leaves frames between clients to us. Returns whether the frame is also for
// this device.
bool ap_receive(ubyte slot, ref const Frame frame)
{
    const data = frame.bytes[0 .. frame.length];
    const client = bl618_client(aps[slot].mac.ptr, frame.station);
    if (!client || client[0 .. 6] != frame.client)
        return false;
    aps[slot].forwards |= frame.four_address;
    if (!aps[slot].forwards)
        return true;
    update_clients(slot);
    if (frame.four_address)
        clients.bridging(frame.station);
    clients.learn(slot, frame.station, data[6 .. 12]);
    if (data[0 .. 6] == aps[slot].mac[])
    {
        if (!frame.four_address || !is_announcement(data, false))
            return true;
        send_announcement(aps[slot].mac, frame.client, true);
        return false;
    }
    const route = clients.route(slot, frame.station, data[0 .. 6]);
    forward(slot, route, frame.station, data);
    return route.host;
}

uint now_ms()
    => cast(uint)(getTime().ticks / 1.msecs.ticks);

void update_clients(ubyte slot)
{
    foreach (ubyte i; 0 .. radio_stations)
    {
        const mac = bl618_client(aps[slot].mac.ptr, i);
        const known = clients.access_point(i) == slot ? clients.address(i) : null;
        if (mac && (!known || *known != mac[0 .. 6]))
            clients.join(i, slot, mac[0 .. 6]);
        else if (!mac && known)
            clients.leave(i);
    }
}

// The access point may still be finishing the login when the first one arrives.
void announce()
{
    --announcements;
    announce_at = getTime() + 300.msecs;
    if (wifi_mgmr_sta_get_bssid(uplink_mac.ptr) == 0)
        send_announcement(sta_mac, uplink_mac, false);
}

void send_announcement(ref const ubyte[6] from, ref const ubyte[6] to, bool reply)
{
    const frame = announcement(to, from, reply);
    bl618_send_ethernet(from.ptr, frame.ptr, frame.length, to.ptr);
}

struct AccessPoint
{
    bool running, starting, stopping;
    bool forwards;   // a client bridges, so frames between clients come to us
    ubyte[6] mac;
    char[33] ssid = 0;
    char[65] key = 0;
}
struct Event
{
    WifiEvent type;
    WifiVif vif;
}
enum { station_interface, ap_interface }
enum InterfaceType : int
{
    station = 0,
    access_point = 2,
    unused = 5,
}

// What wifi_mgmr_ap_start hands to fhost_ap_cfg.
struct ApSettings
{
    ubyte ssid_length;
    char[33] ssid = 0;
    ubyte band, width;
    ushort primary, center, center2;
    uint[3] beacon;
    uint akm;
    char[68] key = 0;
    uint[17] security;
}
static assert(ApSettings.akm.offsetof == 56 && ApSettings.security.offsetof == 128 && ApSettings.sizeof == 196);

struct InterfaceCommand
{
    void* reply_queue;
    uint id;
    ushort vif, aid;
    union
    {
        ubyte type;
        const(ubyte)* client;
    }
}
struct CommandReply
{
    void* queue;
    uint id, status;
}
struct ManagementFrame
{
    int vif;
    ushort length, frequency;
    byte rssi;
    const(ubyte)* data;
}
static assert(InterfaceCommand.type.offsetof == 12 && CommandReply.status.offsetof == 8 && ManagementFrame.data.offsetof == 12);
alias ManagementCallback = extern(C) void function(ManagementFrame* frame, void* context) nothrow @nogc;

// Layouts from the pinned wifi_mgmr_ext.h (RV32 ABI).
struct StationParams
{
    char[33] ssid = 0;
    char[65] key = 0;
    ubyte ssid_len, key_len;
    char[18] bssid = 0;
    ubyte pmf;
}
struct ScanParams
{
    ubyte length;
    char[32] ssid;
    ubyte[6] bssid;
    ubyte filter_bssid;
    int count;
    ubyte[14] channels;
    uint duration;
}
struct ScanItem
{
    uint mode, timestamp;
    int length;
    ubyte channel;
    byte rssi;
    char[33] ssid;
    ubyte[6] bssid;
    byte ppm_abs, ppm_rel;
    ubyte auth, cipher, used, wps;
}
extern(C) alias RawReceiver = void function(const(RawInfo)*, void*) nothrow @nogc;
struct Capture
{
    const(char)* itf;
    ubyte bandwidth;
    ushort primary, center1, center2;
    RawReceiver callback;
    void* context;
}
struct RawInfo
{
    int vif;
    ushort length, frequency;
    byte rssi;
    const(ubyte)* payload;
}
struct ScanOutput { WifiScanResult[] rows; size_t used; }
__gshared StationParams station;
__gshared ScanParams scan;
__gshared ubyte[6] sta_mac;
__gshared bool sta_requested, sta_connected, disconnecting, scan_pending, scan_busy;

extern(C) void connect_sta(void*)
{
    if (!await_monitor_stop())
    {
        wifi_vendor_event(5);
        return;
    }
    version (BL618WifiTrace)
    {
        if (!survey_done && !scan_busy && sta_requested)
        {
            survey_done = survey_running = scan_busy = true;
            scan = ScanParams.init;
            scan.length = station.ssid_len;
            scan.ssid[] = station.ssid[0 .. 32];
            if (wifi_mgmr_sta_scan(&scan) == 0)
                return;
            survey_running = scan_busy = false;
        }
    }
    if (sta_requested && wifi_sta_connect(station.ssid.ptr, station.key_len ? station.key.ptr : null,
        station.bssid[0] ? station.bssid.ptr : null, null, station.pmf, 0, 0, 0) != 0)
        wifi_vendor_event(5);
}

version (BL618WifiTrace)
{
    __gshared bool survey_done, survey_running;
    extern(C) void survey_item(void* count, void*, ScanItem* item)
    {
        ++*cast(uint*)count;
        if (item.length == station.ssid_len && item.ssid[0 .. item.length] == station.ssid[0 .. item.length])
        {
            import urt.driver.bl618.wifi_probe : trace_number;
            trace_number("BL618 STA target channel ", item.channel);
            trace_number("BL618 STA signal attenuation in dB ", cast(uint)-cast(int)item.rssi);
            trace_number("BL618 STA BSSID first 3 bytes ", (uint(item.bssid[0]) << 16) |
                (uint(item.bssid[1]) << 8) | item.bssid[2]);
            trace_number("BL618 STA BSSID last 3 bytes ", (uint(item.bssid[3]) << 16) |
                (uint(item.bssid[4]) << 8) | item.bssid[5]);
        }
    }
}

extern(C) void disconnect_sta(void*)
{
    wifi_sta_disconnect();
    disconnecting = false;
}

extern(C) void start_scan(void*)
{
    if (!await_monitor_stop() || wifi_mgmr_sta_scan(&scan) != 0)
        wifi_vendor_event(9);
}

extern(C) void scan_item(void* context, void*, ScanItem* item)
{
    auto outp = cast(ScanOutput*)context;
    if (outp.used >= outp.rows.length || item.length < 0 || item.length > 32 || item.auth > 7)
        return;
    auto row = &outp.rows[outp.used++];
    row.bssid = item.bssid;
    row.channel = item.channel;
    row.rssi = item.rssi;
    immutable WifiAuth[8] auth = [WifiAuth.open, WifiAuth.wep, WifiAuth.wpa_psk, WifiAuth.wpa2_psk,
        WifiAuth.wpa_wpa2_psk, WifiAuth.wpa2_enterprise, WifiAuth.wpa3_psk, WifiAuth.wpa2_wpa3_psk];
    row.auth = auth[item.auth];
    row.band = WifiBand._2_4ghz;
    row.bandwidth = WifiBandwidth.bw_20mhz;
    row.ssid_len = cast(ubyte)item.length;
    row.ssid_buf[] = item.ssid[0 .. 32];
}

extern(C)
{
    alias FrameReceiver = bool function(const(ubyte)*, const(void)*, ushort, ubyte station, bool four_address) nothrow @nogc;
    void bl618_set_frame_receiver(FrameReceiver receiver);
    int bl618_send_ethernet(const(ubyte)* mac, const(void)* data, ushort length, const(ubyte)* receiver);
    const(ubyte)* bl618_client(const(ubyte)* mac, ubyte station);
    ushort pbuf_copy_partial(const(void)* pbuf, void* data, ushort length, ushort offset);
    int wifi_mgmr_ap_mac_get(ubyte* mac);
    int wifi_mgmr_sta_mac_get(ubyte* mac);
    int wifi_mgmr_ap_sta_info_get(VendorStation* station, ubyte index);
    int wifi_mgmr_ap_stop();
    int bl618_sta_failure(ushort*, ushort*);
    int wifi_sta_disconnect();
    int wifi_sta_connect(const(char)*, const(char)*, const(char)*, const(char)*, ubyte, ushort, ushort, ubyte);
    int wifi_mgmr_sta_get_bssid(ubyte*);
    int wifi_mgmr_sta_channel_get(int*);
    int wifi_mgmr_sta_rssi_get(int*);
    int wifi_mgmr_sniffer_enable(Capture);
    int fhost_set_vif_type(void* link, int index, int type, bool p2p);
    void __real_fhost_rx_set_mgmt_cb(void* context, ManagementCallback callback);
    int __real_fhost_cntrl_cfgrwnx_cmd_send(InterfaceCommand* command, CommandReply* reply);
    int fhost_ap_cfg(int index, ApSettings* settings, void* link);
    extern __gshared void* cntrl_link;
    int wifi_mgmr_sniffer_disable(Capture);
    extern __gshared ubyte[96] chan_env;
    bool __real_chan_tbtt_start(void* vif, uint time);
    int wifi_mgmr_sta_scan(const(ScanParams)*);
    int wifi_mgmr_scan_ap_all(void*, void*, typeof(&scan_item));
}
