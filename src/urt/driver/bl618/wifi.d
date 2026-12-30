module urt.driver.bl618.wifi;

version (BL618):

import urt.driver.bl618.wifi_probe : radio_ready, set_radio_country, start_radio, start_radio_ap;
import urt.driver.bl618.wifi_rtos : rtos_task_create, service_radio_tasks;
import urt.driver.vendor_tasks : task_sleep;
import urt.driver.wifi;
import urt.log : log_error;
import urt.mem.alloc : alloc, free;
import urt.time;

version (BL618WifiTrace)
    import urt.driver.bl618.wifi_trace : trace_checkpoint, trace_phase, trace_restore, TracePhase;

nothrow @nogc:

enum uint num_wifi = 1;
enum bool wifi_selects_country = true;
enum bool wifi_supports_apsta = true;

private bool has_ap(WifiMode value) => value == WifiMode.ap || value == WifiMode.apsta;
private bool has_sta(WifiMode value) => value == WifiMode.sta || value == WifiMode.apsta;

bool wifi_hw_open(ubyte port, ref const WifiConfig config)
{
    if (opened || config.channel > 13 || config.tx_power != 0)
        return false;
    if (!start_radio())
        return false;

    const deadline = getTime() + 2.seconds;
    while (!radio_ready() && getTime() < deadline)
        service_radio_tasks();
    if (!radio_ready() || !set_radio_country(config.country))
        return false;

    channel = config.channel ? config.channel : 6;
    opened = true;
    bl618_set_frame_receiver(&receive_frame);
    return true;
}

void wifi_hw_close(ubyte port)
{
    if (!opened)
        return;
    // Nothing runs the radio tasks once Wi-Fi is closed, and an AP stop that is paused times out half done.
    const deadline = getTime() + 3.seconds;
    while ((!wifi_hw_set_mode(port, WifiMode.none) || starting || stopping || disconnecting || tuning || monitored_channel) && getTime() < deadline)
        wifi_hw_service(port, 0);
    if (tuning || monitored_channel)
        log_error("wifi", "monitor mode has not stopped; the next open will retry");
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
    if (has_ap(mode) && !has_ap(requested) && (ap_running || starting) &&
        !request_ap_stop())
        return false;
    if (has_sta(mode) && !has_sta(requested))
    {
        if (!wifi_hw_sta_disconnect(port))
            return false;
        enqueue(WifiEvent.sta_stopped);
    }
    const add_station = !has_sta(mode) && has_sta(requested);
    mode = requested;
    if (add_station)
        enqueue(WifiEvent.sta_started);
    return true;
}

bool wifi_hw_ap_configure(ubyte port, ref const WifiApConfig config)
{
    if (config.ssid.length == 0 || config.ssid.length >= ssid.length || config.hidden ||
        config.channel > 13 || config.bandwidth != WifiBandwidth.bw_20mhz || starting)
        return false;
    if (config.auth != WifiAuth.open && (config.auth != WifiAuth.wpa2_psk ||
        config.password.length < 8 || config.password.length >= key.length))
        return false;
    if (config.max_clients != wifi_default_ap_clients)
        return false;

    ssid[] = '\0';
    ssid[0 .. config.ssid.length] = config.ssid;
    key[] = '\0';
    if (config.auth == WifiAuth.wpa2_psk)
        key[0 .. config.password.length] = config.password;
    if (sta_connected)
        channel = wifi_hw_get_channel(port);
    else if (config.channel)
        channel = config.channel;

    starting = rtos_task_create(&start_configured_ap, "ap-start".ptr, 0, 2048, null, 10, null) == 0;
    return starting;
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
    if ((vif == WifiVif.ap ? !ap_running : !sta_connected) || data.length > ushort.max)
        return false;
    version (BL618WifiTrace)
        const previous = trace_checkpoint(0x0304);
    const sent = bl618_send_ethernet(vif == WifiVif.ap ? ap_mac.ptr : sta_mac.ptr, data.ptr, cast(ushort)data.length) == 0;
    version (BL618WifiTrace) trace_restore(previous);
    return sent;
}

void wifi_hw_set_rx_callback(ubyte port, WifiRxCallback callback) { rx_callback = callback; }
void wifi_hw_set_event_callback(ubyte port, WifiEventCallback callback) { event_callback = callback; }

void wifi_hw_set_ready_callback(WifiReadyCallback callback)
{
    ready_callback = callback;
    notify_ready();
}

bool wifi_hw_get_mac(ubyte port, WifiVif vif, ref ubyte[6] mac)
    => (vif == WifiVif.ap ? wifi_mgmr_ap_mac_get(mac.ptr) : wifi_mgmr_sta_mac_get(mac.ptr)) == 0;

bool wifi_hw_set_channel(ubyte port, ubyte requested)
{
    if (requested > 13 || (ap_running && requested != channel))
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
bool wifi_hw_set_tx_power(ubyte port, byte power) => power == 0;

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
    if (opened && !tuning && monitored_channel != wanted_monitor_channel())
        tuning = rtos_task_create(&tune_monitor, "monitor".ptr, 0, 1536, null, 10, null) == 0;
    while (opened && budget && event_read != event_write)
    {
        const event = events[event_read++ % events.length];
        version (BL618WifiTrace) trace_checkpoint(0x0302);
        if (event_callback)
            event_callback(Wifi(port), event, null);
        --budget;
    }
    while (opened && budget && read_index != write_index)
    {
        auto frame = &frames[read_index++ % frames.length];
        version (BL618WifiTrace) trace_checkpoint(0x0303);
        if (rx_callback)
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

MonoTime wifi_hw_service_deadline(ubyte port) => getTime() + 2.msecs;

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
            wifi_hw_get_mac(0, WifiVif.ap, ap_mac);
            ap_running = true;
            starting = false;
            event = WifiEvent.ap_started;
            break;
        case 12:
            version (BL618WifiTrace) trace_phase(TracePhase.ap_stopped);
            ap_running = false;
            starting = false;
            event = WifiEvent.ap_stopped;
            break;
        default:
            return;
    }
    enqueue(event);
    if ((event == WifiEvent.sta_connected || event == WifiEvent.ap_started) &&
        sta_connected && ap_running && has_ap(mode) && channel != wifi_hw_get_channel(0))
        request_ap_stop();
}

private void enqueue(WifiEvent event)
{
    if (!opened)
        return;
    if (event_write - event_read == events.length)
        ++event_drops;
    else
        events[event_write++ % events.length] = event;
    notify_ready();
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
        return true;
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
void wifi_hw_set_raw_rx_callback(ubyte port, WifiRawRxCallback callback) { raw_callback = callback; }

private:

struct Frame
{
    ubyte[1518] bytes;
    ushort length;
    WifiVif vif;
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
__gshared Frame[4] frames;
__gshared WifiEvent[4] events;
__gshared uint read_index, write_index, event_read, event_write, rx_drops, event_drops;
__gshared WifiReadyCallback ready_callback;
__gshared WifiRxCallback rx_callback;
__gshared WifiEventCallback event_callback;
__gshared WifiRawRxCallback raw_callback;
__gshared RawFrame[8] raw_frames;
__gshared uint raw_read, raw_write, raw_drops;
__gshared ubyte monitored_channel;
__gshared bool tuning;
__gshared WifiMode mode;
__gshared bool opened, ap_running, starting;
__gshared ubyte channel;
__gshared ubyte[6] ap_mac;
__gshared char[33] ssid;
__gshared char[65] key;

void notify_ready()
{
    if (ready_callback)
        ready_callback();
}

ubyte wanted_monitor_channel()
    => mode == WifiMode.monitor && raw_callback && !ap_running && !starting && !disconnecting && !scan_busy
        ? channel : 0;

extern(C) void tune_monitor(void*)
{
    enum int retry_ms = 1000;
    const wanted = wanted_monitor_channel();
    const frequency = cast(ushort)(2407 + 5 * wanted);
    auto capture = Capture("wl0".ptr, 0, frequency, frequency, 0, &receive_raw, null);
    enum { ap_interface = 1, unused = 5 };
    // A stopped access point stays registered, and the library won't capture beside it.
    if (wanted)
        fhost_set_vif_type(cntrl_link, ap_interface, unused, false);
    if ((wanted ? wifi_mgmr_sniffer_enable(capture) : wifi_mgmr_sniffer_disable(capture)) == 0)
        monitored_channel = wanted;
    else
        task_sleep(retry_ms);
    tuning = false;
}

// The station interface is ours again once the capture has stopped. A refused stop is retried from
// wifi_hw_service, so a caller that gives up here can succeed later.
bool await_monitor_stop()
{
    const deadline = getTime() + 3.seconds;
    while ((tuning || monitored_channel) && getTime() < deadline)
        task_sleep(5);
    return !tuning && !monitored_channel;
}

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
    notify_ready();
}

extern(C) void start_configured_ap(void*)
{
    if (!await_monitor_stop() || !opened || !has_ap(mode) || start_radio_ap(ssid.ptr, key[0] ? key.ptr : null,
        key[0] ? "WPA2".ptr : null, channel) != 0)
        wifi_vendor_event(12);
}

// The AP lifecycle starts it on the station's channel after the stopped event.
private bool request_ap_stop()
{
    if (stopping)
        return true;
    stopping = rtos_task_create(&stop_ap, "ap-stop".ptr, 0, 1536, null, 10, null) == 0;
    return stopping;
}

__gshared bool stopping;

extern(C) void stop_ap(void*)
{
    if (wifi_mgmr_ap_stop() == 0 && ap_running)
        wifi_vendor_event(12);
    stopping = false;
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

extern(C) void receive_frame(const(ubyte)* address, const(void)* packet, ushort length)
{
    const ap = ap_running && address[0 .. 6] == ap_mac[];
    if (!opened || (!ap && !(sta_connected && address[0 .. 6] == sta_mac[])))
        return;
    if (length > Frame.bytes.length || write_index - read_index == frames.length)
    {
        ++rx_drops;
        return;
    }
    auto frame = &frames[write_index % frames.length];
    if (pbuf_copy_partial(packet, frame.bytes.ptr, length, 0) != length)
        return;
    frame.vif = ap ? WifiVif.ap : WifiVif.sta;
    frame.length = length;
    ++write_index;
    notify_ready();
}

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
    alias FrameReceiver = void function(const(ubyte)*, const(void)*, ushort) nothrow @nogc;
    void bl618_set_frame_receiver(FrameReceiver receiver);
    int bl618_send_ethernet(const(ubyte)* mac, const(void)* data, ushort length);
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
    extern __gshared void* cntrl_link;
    int wifi_mgmr_sniffer_disable(Capture);
    extern __gshared ubyte[96] chan_env;
    bool __real_chan_tbtt_start(void* vif, uint time);
    int wifi_mgmr_sta_scan(const(ScanParams)*);
    int wifi_mgmr_scan_ap_all(void*, void*, typeof(&scan_item));
}
