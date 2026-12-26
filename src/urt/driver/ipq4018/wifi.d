module urt.driver.ipq4018.wifi;

version (IPQ4018):

import urt.driver.ipq4018.radio : Encapsulation, no_tid, num_radios, RadioBoot, RadioImages, RadioSink, Received;
import urt.driver.irq : irq_handler_set, irq_line_disable, irq_line_enable, irq_line_set_priority;
import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.wifi;
import urt.driver.wpa;
import urt.driver.wpa.beacon : build_beacon_head, build_beacon_tail, matches_ap_probe;
import urt.driver.wpa.ht;
import urt.driver.wpa.region;
import urt.driver.wpa.reorder : ReorderWindow;
import urt.log;
import urt.time;

nothrow @nogc:

enum uint num_wifi = num_radios;
enum ubyte wifi_default_ap_clients = 8;
enum ubyte wifi_max_ap_clients = 8;
enum bool wifi_supports_apsta = true;
enum bool wifi_ap_follows_sta_channel = true;
enum bool wifi_selects_width = true;
enum bool wifi_selects_country = true;

// The board supplies its radio firmware and factory data before a radio opens. The memory must stay valid.
void wifi_hw_set_images(ubyte port, RadioImages images)
{
    _ports[port].images = images;
}

ubyte wifi_hw_supported_bands(ubyte port) pure
    => cast(ubyte)(1 << (port ? WifiBand._5ghz : WifiBand._2_4ghz));

void wifi_hw_set_ready_callback(WifiReadyCallback callback)
{
    _ready = callback;
    if (callback)
        callback();
}

bool wifi_hw_open(ubyte port, ref const WifiConfig cfg)
{
    auto p = &_ports[port];
    if (p.opened || cfg.max_width > 80 || p.images.calibration.length < 12 || (cfg.channel && !frequency(port, cfg.channel)))
        return false;
    p.open(port, cfg);
    wake();
    return true;
}

void wifi_hw_close(ubyte port)
{
    _ports[port].close();
}

bool wifi_hw_set_mode(ubyte port, WifiMode mode)
{
    _ports[port].set_mode(mode);
    wake();
    return true;
}

bool wifi_hw_ap_configure(ubyte port, ref const WifiApConfig cfg)
{
    const configured = _ports[port].configure_ap(cfg);
    wake();
    return configured;
}

bool wifi_hw_sta_configure(ubyte port, ref const WifiStaConfig cfg)
    => _ports[port].configure_station(cfg);

bool wifi_hw_sta_connect(ubyte port)
{
    auto p = &_ports[port];
    if (!p.runs_station || !p.network_length)
        return false;
    p.join_wanted = true;
    wake();
    return true;
}

bool wifi_hw_sta_disconnect(ubyte port)
{
    _ports[port].abandon();
    wake();
    return true;
}

const(char)[] wifi_hw_sta_status_message(ubyte port)
    => _ports[port].station_message;

bool wifi_hw_service(ubyte port, size_t budget)
    => _ports[port].service();

MonoTime wifi_hw_service_deadline(ubyte port)
    => _ports[port].deadline;

bool wifi_hw_get_mac(ubyte port, WifiVif vif, ref ubyte[6] mac)
{
    if (_ports[port].images.calibration.length < 12)
        return false;
    mac = _ports[port].images.calibration[6 .. 12];
    // Locally administered, so the two interfaces of one radio differ.
    if (vif == WifiVif.ap)
        mac[0] |= 2;
    return true;
}

bool wifi_hw_get_capability(ubyte port, WifiBand band, ref WifiCapability caps)
{
    caps = WifiCapability(band, port ? WifiPhyMode.ac : WifiPhyMode.n, _ports[port].width_limit, streams);
    return true;
}

ubyte wifi_hw_get_channel(ubyte port)
    => _ports[port].channel;

bool wifi_hw_set_channel(ubyte port, ubyte channel)
{
    if (!frequency(port, channel))
        return false;
    _ports[port].fixed_channel = channel;
    wake();
    return true;
}

void wifi_hw_set_event_callback(ubyte port, WifiEventCallback callback)
{
    _ports[port].on_event = callback;
}

void wifi_hw_set_rx_callback(ubyte port, WifiRxCallback callback)
{
    _ports[port].on_receive = callback;
}

void wifi_hw_set_raw_rx_callback(ubyte port, WifiRawRxCallback callback)
{
    _ports[port].on_raw = callback;
}

bool wifi_hw_tx(ubyte port, WifiVif vif, const(ubyte)[] data)
    => _ports[port].send(vif, data);

bool wifi_hw_raw_tx(ubyte port, const(ubyte)[] frame)
{
    auto p = &_ports[port];
    return p.running && p.links[monitor_link] == Link.up && p.may_start(p.channel) && frame.length >= 10 && p.radio.transmit(monitor_link, frame, Encapsulation.raw, true) >= 0;
}

bool wifi_hw_ap_set_max_clients(ubyte port, ubyte max_clients)
{
    _ports[port].max_clients = max_clients < wifi_max_ap_clients ? max_clients : wifi_max_ap_clients;
    return true;
}

size_t wifi_hw_ap_get_clients(ubyte port, WifiStaInfo[] buffer)
{
    size_t count;
    foreach (ref client; _ports[port].clients)
    {
        if (client.state == ClientState.open && count < buffer.length)
            buffer[count++] = WifiStaInfo(client.mac, client.rssi);
    }
    return count;
}

bool wifi_hw_scan_start(ubyte port, ref const WifiScanConfig cfg)
{
    const started = _ports[port].request_scan(cfg);
    wake();
    return started;
}

void wifi_hw_scan_stop(ubyte port)
{
    _ports[port].stop_scan();
}

size_t wifi_hw_scan_get_results(ubyte port, WifiScanResult[] buffer)
    => _ports[port].scan_results(buffer);

byte wifi_hw_get_rssi(ubyte port)
    => _ports[port].station_rssi;

bool wifi_hw_get_sta_link_info(ubyte port, ref WifiStaLinkInfo info)
{
    auto p = &_ports[port];
    if (p.station != Station.connected)
        return false;
    info = WifiStaLinkInfo.init;
    info.bssid = p.bss.bssid;
    info.rssi = p.station_rssi;
    info.band = port ? WifiBand._5ghz : WifiBand._2_4ghz;
    info.phy_mode = p.bss.ability.vht && port ? WifiPhyMode.ac : p.bss.ability.ht ? WifiPhyMode.n : port ? WifiPhyMode.a : WifiPhyMode.g;
    info.bandwidth = p.station_width;
    info.nss = cast(ubyte)common_streams(p.bss.ability, port != 0);
    info.short_gi = (p.bss.ability.ht_caps & (ht_short_guard_20 | ht_short_guard_40)) != 0;
    return true;
}

bool wifi_hw_set_tx_power(ubyte port, byte power)
{
    if (power < 0)
        return false;
    _ports[port].set_power(power);
    return true;
}

private:

enum uint station_link = 0, ap_link = 1, monitor_link = 2;
enum byte noise_floor = -95;
enum ubyte streams = 2;
enum ubyte default_power = 10, highest_power = 17, antenna_gain = 3;
enum uint second_above = 1 << 6, passive = 1 << 7, radar = 1 << 10, high_rate = 1 << 11, higher_rate = 1 << 12;

enum Command : uint
{
    start_scan = 0x9000,
    stop_scan = 0x9001,
    scan_channels = 0x9002,
    set_region = 0x9006,
    radio_parameter = 0x9008,
    access_parameters = 0x900b,
    create = 0x9013,
    start = 0x9015,
    up = 0x9017,
    stop = 0x9018,
    down = 0x9019,
    link_parameter = 0x901c,
    install_key = 0x901d,
    create_peer = 0x9022,
    delete_peer = 0x9023,
    flush_peer = 0x9024,
    peer_parameter = 0x9025,
    associate_peer = 0x9026,
    power_save = 0x9039,
}

enum Link : ubyte { down, starting, up, refused, stopping }
enum ClientState : ubyte { free, mapping, answering, keying, open, leaving }
enum Station : ubyte { idle, deriving, finding, clearing, starting, mapping, authenticating, associating, keying, connected, leaving }
enum Scan : ubyte { none, waiting, running, stopping }

// The newest frame of each traffic class, to tell repeats and replays.
struct Heard
{
    ushort[no_tid + 1] sequence = ushort.max;
    ulong[no_tid + 1] packet_number;
}

struct Client
{
    ubyte[6] mac;
    ClientState state;
    bool again, rejoin, evict, unmapped, short_preamble;
    ubyte peers, rate_count, unheard;
    byte rssi;
    ushort capability, response;
    ubyte[16] rates;
    Ability ability;
    Heard heard;
    MonoTime deadline;
}

struct Port
{
nothrow @nogc:

    RadioBoot radio;
    RadioImages images;
    WifiEventCallback on_event;
    WifiRxCallback on_receive;
    WifiRawRxCallback on_raw;
    MonoTime deadline, retry_at, ready_since;
    WifiMode mode;
    ubyte index, channel, fixed_channel, power, failures;
    bool opened, started, ready, station_announced;
    Link[3] links;
    ubyte[6][2] macs;
    ubyte[528] owners;
    Ability own;
    WifiBandwidth ap_width, station_width, width_limit;
    WifiRegion region;
    MonoTime next_refusal;
    bool region_known;
    ReorderWindow[no_tid][wifi_max_ap_clients + 1] windows;
    ubyte passing;
    bool passing_plain;
    ushort sequence;

    // Access point
    ubyte[32] ap_name;
    ubyte ap_length, ap_channel, max_clients, ap_current;
    bool ap_wanted, ap_restart, ap_reported, ap_secured, ap_hidden, ap_isolated, group_installed, beacons_due;
    ubyte[8] sleeping;
    uint beacons;
    Client[wifi_max_ap_clients] clients;
    WpaApAuthenticator authenticator;

    // Station
    Station station;
    ubyte[32] network;
    char[64] password;
    ubyte network_length, password_length, attempts;
    bool join_wanted, derived, report_loss, station_peer_gone;
    ubyte station_peers;
    byte station_rssi;
    ubyte[6] wanted_bssid;
    ushort association, failure, group_sequence;
    Heard heard;
    ulong group_number, next_group_number;
    bool group_changed;
    const(char)[] station_message;
    MonoTime station_deadline, last_heard;
    Bss bss;
    WpaStaSupplicant supplicant;

    // Scan
    Scan scan;
    bool scan_joining;
    WifiScanConfig scan_config;
    ubyte[32] scan_name;
    MonoTime scan_deadline;
    Bss[32] found;
    byte[32] found_rssi;
    ubyte found_count;

    bool running() const => ready && radio.step == RadioBoot.Step.running;
    bool runs_station() const => opened && (mode == WifiMode.sta || mode == WifiMode.apsta);
    bool runs_ap() const => opened && (mode == WifiMode.ap || mode == WifiMode.apsta);

    void open(ubyte port, ref const WifiConfig cfg)
    {
        index = port;
        opened = true;
        mode = WifiMode.none;
        // 2.4 GHz has room for few 40 MHz channels, so they are only used on request.
        const width = cfg.max_width ? cfg.max_width : port ? 80 : 20;
        width_limit = width < 40 ? WifiBandwidth.bw_20mhz : width < 80 || !port ? WifiBandwidth.bw_40mhz : WifiBandwidth.bw_80mhz;
        region_known = find_wifi_region(cfg.country, region);
        if (!region_known)
        {
            region = unknown_region;
            if (cfg.country[0])
                log_warning("wifi", "country ", cast(const(char)[])cfg.country[], " is not known, so radio ", port, " keeps to what nearly every country allows");
        }
        fixed_channel = cfg.channel;
        channel = cfg.channel;
        failures = 0;
        retry_at = MonoTime.init;
        max_clients = wifi_default_ap_clients;
        set_power(cfg.tx_power);
        wifi_hw_get_mac(port, WifiVif.sta, macs[station_link]);
        wifi_hw_get_mac(port, WifiVif.ap, macs[ap_link]);
        authenticator.hooks.send_eapol = &ap_send_key;
        authenticator.hooks.install_pairwise_key = &ap_install_pair;
        authenticator.hooks.install_group_key = &ap_install_group;
        authenticator.hooks.handshake_complete = &ap_handshake;
        supplicant.hooks.send_eapol = &station_send_key;
        supplicant.hooks.install_pairwise_key = &station_install_pair;
        supplicant.hooks.install_group_key = &station_install_group;
        supplicant.hooks.auth_done = &station_handshake;
    }

    void close()
    {
        on_event = null;
        on_receive = null;
        on_raw = null;
        opened = false;
        // A stopped radio has no clock, and touching its registers then would stall the CPU.
        irq_line_disable(interrupt_line + index);
        radio.stop();
        const timer = GenericTimer.from_cpu();
        const end = timer.read() + timer.frequency / 10;
        while (!radio.settled && timer.read() < end)
            radio.advance(timer);
        forget();
        ap_wanted = join_wanted = started = false;
    }

    void set_mode(WifiMode value)
    {
        mode = value;
        if (!runs_ap)
            ap_wanted = false;
        if (!runs_station)
            abandon();
    }

    void set_power(int dbm)
    {
        power = cast(ubyte)(2 * (!dbm ? default_power : dbm > highest_power ? highest_power : dbm));
        if (running)
            radio_parameter(index ? 4 : 3, power);
    }

    // Half dBm, as the firmware counts it.
    uint ceiling(uint number) const
    {
        const limit = region.limit(number).dbm;
        const most = limit > antenna_gain ? limit - antenna_gain : 0;
        return 2 * (most < highest_power ? most : highest_power);
    }

    bool may_start(uint number) const
    {
        const limit = region.limit(number);
        return frequency(index, number) && limit.dbm && !limit.quiet && !needs_radar_check(number);
    }

    bool service()
    {
        if (!opened)
        {
            deadline = MonoTime.init;
            return false;
        }
        const now = getTime();
        _current = &this;
        if (radio.settled)
        {
            if (started)
            {
                started = false;
                log_error("wifi", "radio ", index, " stopped: ", radio.error);
                forget();
                const pause = failures < 5 ? 1 << failures : 30;
                ++failures;
                retry_at = now + seconds(pause);
            }
            if (now < retry_at)
            {
                deadline = retry_at;
                return false;
            }
            started = radio.start(index, images, RadioSink(&handle_event, &handle_frame, &handle_session, &handle_sent, &handle_mapped, &handle_unmapped));
            if (!started)
            {
                retry_at = deadline = now + seconds(30);
                return false;
            }
        }
        const timer = GenericTimer.from_cpu();
        const was_ready = ready;
        if (running)
            radio.acknowledge();
        uint delay = radio.advance(timer);
        if (radio.step == RadioBoot.Step.running)
        {
            if (!was_ready)
                prepare();
            step(now);
            // The interrupt carries traffic. This only has to be soon enough for timeouts.
            delay = settled && !radio.held ? 100 : 10;
            if (!was_ready)
                delay = 1;
            else if (radio.step == RadioBoot.Step.running)
                radio.arm();
        }
        else if (was_ready)
            irq_line_disable(interrupt_line + index);
        deadline = now + msecs(delay ? delay : 1);
        return station == Station.deriving || (running && radio.unfinished);
    }

    bool settled() const
    {
        foreach (ref client; clients)
        {
            if (client.state != ClientState.free && client.state != ClientState.open)
                return false;
        }
        return !links_moving && scan == Scan.none && (station == Station.idle || station == Station.connected) && !join_wanted;
    }

    // Drops everything that lived in the radio.
    void forget()
    {
        const lost_station = station > Station.deriving && report_loss, lost_ap = ap_wanted && ap_reported, lost_scan = scan != Scan.none && !scan_joining;
        ready = monitor_created = monitor_raised = false;
        if (station == Station.deriving)
            join_wanted = true;
        links[] = Link.down;
        owners[] = 0;
        foreach (ref peer; windows)
            peer[] = ReorderWindow.init;
        foreach (ref client; clients)
        {
            const gone = client.state == ClientState.open;
            authenticator.station_leave(client.mac);
            const mac = client.mac;
            client = Client.init;
            if (gone)
                report(WifiEvent.ap_sta_disconnected, mac.ptr);
        }
        beacons_due = group_installed = ap_reported = false;
        station = Station.idle;
        station_peers = 0;
        scan = Scan.none;
        if (lost_ap)
        {
            ap_wanted = false;
            report(WifiEvent.ap_stopped);
        }
        if (lost_station)
            disconnected("Radio restarted", 1);
        if (station_announced)
        {
            station_announced = false;
            report(WifiEvent.sta_stopped);
        }
        if (lost_scan)
        {
            found_count = 0;
            report(WifiEvent.scan_done);
        }
    }

    void prepare()
    {
        irq_handler_set(interrupt_line + index, index ? &second_interrupt : &first_interrupt);
        irq_line_set_priority(interrupt_line + index, 0xa0);
        irq_line_enable(interrupt_line + index);
        ready = true;
        ready_since = getTime();
        log_info("wifi", "radio ", index, " ready");
        static immutable uint[2][7] settings = [[1, 3], [2, 3], [34, 1], [10, 1], [35, 0], [37, 1], [13, 320]];
        foreach (ref setting; settings)
            radio_parameter(setting[0], setting[1]);
        radio_parameter(index ? 4 : 3, power);
        own = ability();
        // Smallest and largest contention window, wait, and longest turn in microseconds, for each access class.
        static immutable uint[24] access = [15, 1023, 3, 0, 0, 0, 15, 1023, 7, 0, 0, 0, 7, 15, 2, 3008, 0, 0, 3, 7, 2, 1504, 0, 0];
        radio.command(Command.access_parameters, access);

        if (region_known)
        {
            // The radio adds its own limits for each regulator, from its calibration.
            static immutable uint[2][3] codes = [[0x3a, 0x10], [0x37, 0x30], [0x87, 0x40]];
            const code = codes[region.regulator];
            const uint[6] words = [code[0], code[0], code[0], code[1], code[1], 0];
            radio.command(Command.set_region, words);
        }

        uint[1 + 24 * 6] list = 0;
        uint i;
        foreach (number; channels(index))
        {
            const limit = region.limit(number);
            if (!limit.dbm)
                continue;
            const most = ceiling(number);
            const mhz = frequency(index, number);
            list[1 + i * 6] = list[2 + i * 6] = mhz;
            list[4 + i * 6] = (index ? high_rate | higher_rate : 1 | high_rate) | (centre_channel(number, WifiBandwidth.bw_40mhz) > number ? second_above : 0) | (needs_radar_check(number) ? passive | radar : limit.quiet ? passive : 0);
            list[5 + i * 6] = most << 8 | most << 16;
            list[6 + i * 6] = most << 8;
            ++i;
        }
        list[0] = i;
        radio.command(Command.scan_channels, list[0 .. 1 + i * 6]);

        create_link(station_link, 2, macs[station_link]);
        create_link(ap_link, 1, macs[ap_link]);
        peer_command(Command.create_peer, ap_link, macs[ap_link], 0);
        static immutable uint[2][7] ap_settings = [[3, 100], [13, 1], [40, 60], [41, 90], [42, 120], [34, streams], [50, 2]];
        foreach (ref setting; ap_settings)
            link_parameter(ap_link, setting[0], setting[1]);
        // Nobody acknowledges a broadcast, so they go at the slowest rate: 1 Mbps, or 6 at 5 GHz.
        const uint slowest = index ? 0x03 : 0x43;
        link_parameter(ap_link, 35, slowest);
        link_parameter(ap_link, 36, slowest);
        link_parameter(station_link, 34, streams);
        link_parameter(station_link, 50, 2);
        const uint[2] awake = [station_link, 0];
        radio.command(Command.power_save, awake);
    }

    void step(MonoTime now)
    {
        if (runs_station && !station_announced)
        {
            station_announced = true;
            report(WifiEvent.sta_started);
        }
        else if (!runs_station && station_announced)
        {
            station_announced = false;
            report(WifiEvent.sta_stopped);
        }
        step_scan(now);
        step_station(now);
        step_ap(now);
        step_monitor();
        step_windows(now);
        if (failures && now - ready_since > seconds(60))
            failures = 0;
    }

    // ---- links ----

    void create_link(uint link, uint type, ref const ubyte[6] mac)
    {
        const uint[5] words = [link, type, 0, low(mac), high(mac)];
        radio.command(Command.create, words);
    }

    void start_link(uint link, ubyte number, WifiBandwidth width, bool modern, scope const(ubyte)[] name = null, bool hidden = false)
    {
        uint[32] words = 0;
        words[0] = frequency(index, number);
        words[1] = words[0] + (centre_channel(number, width) - number) * 5;
        words[3] = !modern ? index ? 0 : 1 : width == WifiBandwidth.bw_80mhz ? 10 : (width == WifiBandwidth.bw_40mhz ? 6 : 4) + (index ? 0 : 1);
        const most = ceiling(number);
        words[4] = most << 8 | most << 16;
        words[5] = most << 8;
        words[6] = link;
        if (link == ap_link)
        {
            words[8] = 100;
            words[9] = 1;
            words[10] = hidden ? 1 : 0;
        }
        words[11] = cast(uint)name.length;
        (cast(ubyte*)(words.ptr + 12))[0 .. name.length] = name[];
        links[link] = Link.starting;
        radio.command(Command.start, words);
    }

    void raise_link(uint link, uint id, ref const ubyte[6] mac)
    {
        const uint[4] words = [link, id, low(mac), high(mac)];
        radio.command(Command.up, words);
    }

    void lower_link(uint link)
    {
        const uint[1] words = [link];
        radio.command(Command.down, words);
    }

    // The link counts as down once the firmware says so.
    void stop_link(uint link)
    {
        const uint[1] words = [link];
        radio.command(Command.stop, words);
        links[link] = Link.stopping;
    }

    void radio_parameter(uint id, uint value)
    {
        const uint[2] words = [id, value];
        radio.command(Command.radio_parameter, words);
    }

    void link_parameter(uint link, uint id, uint value)
    {
        const uint[3] words = [link, id, value];
        radio.command(Command.link_parameter, words);
    }

    void peer_command(Command id, uint link, ref const ubyte[6] mac, uint value)
    {
        const uint[4] words = [link, low(mac), high(mac), value];
        radio.command(id, words[0 .. id == Command.delete_peer ? 3 : 4]);
    }

    void remove_peer(uint link, ref const ubyte[6] mac)
    {
        peer_command(Command.flush_peer, link, mac, ~(1u << 17));
        peer_command(Command.delete_peer, link, mac, 0);
    }

    void authorise(uint link, ref const ubyte[6] mac)
    {
        const uint[5] words = [link, low(mac), high(mac), 3, 1];
        radio.command(Command.peer_parameter, words);
    }

    void associate(uint link, ref const ubyte[6] mac, uint id, uint capability, scope const(ubyte)[] rates, ref const Ability peer, WifiBandwidth width, bool secured)
    {
        uint[89] words = 0;
        words[0] = low(mac);
        words[1] = high(mac);
        words[2] = link;
        words[3] = 1;
        words[4] = id;
        words[5] = 1 | (peer.wmm ? 2 : 0) | (secured ? 4 : 0);
        words[6] = capability;
        words[7] = 10;
        words[12] = cast(uint)rates.length;
        bool modern;
        foreach (i, rate; rates)
        {
            const cck = rate == 2 || rate == 4 || rate == 11 || rate == 22;
            modern |= !cck;
            (cast(ubyte*)(words.ptr + 13))[i] = cast(ubyte)(rate | (cck ? 0x80 : 0));
        }
        words[80] = 1;
        words[82] = index ? 0 : modern ? 1 : 2;
        words[87] = 0xff;
        if (peer.ht)
            describe_peer(words, peer, peer.width < width ? peer.width : width);
        radio.command(Command.associate_peer, words);
    }

    void describe_peer(ref uint[89] words, ref const Ability peer, WifiBandwidth width)
    {
        const wide = width >= WifiBandwidth.bw_40mhz, fast = peer.vht && index;
        words[5] |= 0x1000 | (wide ? 0x2000 : 0) | (peer.ht_caps & (ht_send_stbc | ht_receive_stbc) ? 0x8000 : 0) | (peer.ht_caps & ht_ldpc ? 0x1_0000 : 0);
        words[8] = peer.ht_caps;
        words[9] = (1 << 13 + (peer.ampdu & 3)) - 1;
        static immutable ubyte[8] spacing = [0, 1, 1, 1, 2, 4, 8, 16];
        words[10] = spacing[peer.ampdu >> 2 & 7];
        words[11] = 8 | (wide ? 2 : 0) | (peer.ht_caps & (ht_short_guard_20 | ht_short_guard_40) ? 4 : 0) | (peer.ht_caps & ht_send_stbc ? 0x20 : 0)
            | (peer.ht_caps & ht_receive_stbc) >> 8 << 6 | (peer.ht_rates[1] ? 1 : 0);
        auto list = cast(ubyte*)(words.ptr + 47);
        foreach (ubyte rate; 0 .. streams * 8)
        {
            if (peer.ht_rates[rate / 8] & 1 << rate % 8)
                list[words[46]++] = rate;
        }
        // The firmware stops on an empty list, so a client that names no rates gets the compulsory ones.
        if (!words[46])
        {
            words[46] = 8;
            foreach (ubyte rate; 0 .. 8)
                list[rate] = rate;
        }
        words[80] = common_streams(peer, fast);
        words[82] = (wide ? 6 : 4) + (index ? 0 : 1);
        if (!fast)
            return;
        const longest = (1 << 13 + (peer.vht_caps >> 23 & 7)) - 1;
        if (longest > words[9])
            words[9] = longest;
        words[5] |= 0x200_0000 | (width == WifiBandwidth.bw_80mhz ? 0x400_0000 : 0);
        words[81] = peer.vht_caps;
        words[82] = 8 + width;
        words[83] = peer.vht_receive_rate;
        words[84] = peer.vht_receive;
        words[85] = peer.vht_send_rate;
        words[86] = peer.vht_send;
    }

    Ability ability() const
    {
        const uint ht = radio.ht_ability, vht = radio.vht_ability;
        const wide = width_limit >= WifiBandwidth.bw_40mhz;
        Ability found;
        found.wmm = found.ht = true;
        found.vht = index != 0;
        found.width = width_limit;
        found.ht_caps = cast(ushort)(ht_no_power_save | (ht & 0x2 ? ht_short_guard_20 : 0) | (ht & 0x8 ? ht_send_stbc : 0) | (ht & 0x30) << 4
            | (ht & 0x40 || (ht & 0x3000) == 0x3000 ? ht_ldpc : 0) | (vht & 3 ? ht_long_amsdu : 0)
            | (wide ? ht_wide | (index ? 0 : ht_cck_at_40) | (ht & 0x800 ? ht_short_guard_40 : 0) : 0));
        // 64 KiB bundles, with 8 microseconds between frames.
        found.ampdu = 3 | 6 << 2;
        found.ht_rates[] = 0xff;
        // Beam forming is left out, because nothing here sets it up.
        found.vht_caps = vht & 0x3380_03b3;
        found.vht_receive = found.vht_send = 0xfffa;
        return found;
    }

    size_t put_abilities(ubyte[] dst, size_t p, bool network, ref const Ability peer)
    {
        if (network || peer.ht)
        {
            p = put_ht_capability(dst, p, own);
            if (network)
                p = put_ht_operation(dst, p, ap_current, ap_width, mixed_clients);
            if (index && (network || peer.vht))
            {
                p = put_vht_capability(dst, p, own);
                if (network)
                    p = put_vht_operation(dst, p, ap_current, ap_width);
            }
        }
        return network || peer.wmm ? put_wmm(dst, p, network) : p;
    }

    bool mixed_clients() const
    {
        foreach (ref client; clients)
        {
            if (client.state >= ClientState.answering && client.state <= ClientState.open && !client.ability.ht)
                return true;
        }
        return false;
    }

    bool install_key(uint link, ref const ubyte[6] mac, uint key_index, bool group, scope const(ubyte)[] key)
    {
        if (key.length != 16)
            return false;
        uint[27] words = 0;
        words[0] = link;
        words[1] = low(mac);
        words[2] = high(mac);
        words[3] = key_index;
        words[4] = group ? 1 : 0;
        words[5] = 4;
        words[20] = 16;
        (cast(ubyte*)(words.ptr + 23))[0 .. 16] = key[];
        return radio.command(Command.install_key, words);
    }

    int send_management(uint link, ubyte[] frame)
    {
        sequence = (sequence + 1) & 0xfff;
        frame[22] = cast(ubyte)(sequence << 4);
        frame[23] = cast(ubyte)(sequence >> 4);
        return radio.transmit(link, frame, Encapsulation.management);
    }

    bool send_key_frame(uint link, ref const ubyte[6] to, scope const(ubyte)[] payload, bool plain)
    {
        ubyte[14 + wpa_max_eapol_len] frame = void;
        if (payload.length > wpa_max_eapol_len)
            return false;
        frame[0 .. 6] = to;
        frame[6 .. 12] = macs[link];
        frame[12] = 0x88;
        frame[13] = 0x8e;
        frame[14 .. 14 + payload.length] = payload[];
        const client = link == ap_link ? find_client(to[]) : null;
        const wmm = link == station_link ? bss.ability.wmm : client && client.ability.wmm;
        return radio.transmit(link, frame[0 .. 14 + payload.length], Encapsulation.ethernet, plain, wmm && !plain ? 7 : 16) >= 0;
    }

    // ---- scan ----

    bool request_scan(ref const WifiScanConfig cfg)
    {
        if (!opened || scan != Scan.none || cfg.ssid.length > 32 || (cfg.channel && !frequency(index, cfg.channel)))
            return false;
        if (station > Station.idle && station < Station.connected)
            return false;
        scan_config = cfg;
        scan_name[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid;
        scan_config.ssid = cast(const(char)[])scan_name[0 .. cfg.ssid.length];
        scan_joining = false;
        scan = Scan.waiting;
        return true;
    }

    void stop_scan()
    {
        if (scan_joining)
            return;
        if (scan == Scan.waiting)
            scan = Scan.none;
        else if (scan == Scan.running)
        {
            const uint[4] words = [0xa001, 0xa001, 0, station_link];
            radio.command(Command.stop_scan, words);
            scan = Scan.stopping;
        }
    }

    bool links_moving() const
    {
        foreach (link; links)
        {
            if (link == Link.starting || link == Link.stopping)
                return true;
        }
        return false;
    }

    void step_scan(MonoTime now)
    {
        if (scan == Scan.waiting && !links_moving)
            begin_scan(now);
        else if (scan >= Scan.running && now > scan_deadline)
            radio_fault("scan did not finish");
    }

    void begin_scan(MonoTime now)
    {
        uint[18 + 24 + 14] words = 0;
        const quiet = scan_config.passive;
        const uint dwell = scan_config.dwell_ms;
        // A hidden network only answers when asked by name, and one lost frame would miss it.
        const named = scan_config.ssid.length != 0;
        const uint[16] common = [0xa001, 0xa001, station_link, 1, 0x11f, dwell ? dwell : named ? 100 : 50, dwell ? dwell : 150, 50, 500, named ? 30 : 0, 0, 0, 20_000, 5, quiet ? 1 : index ? 8 : 12, 0];
        words[0 .. 16] = common;
        words[16] = 1;
        uint count;
        foreach (number; channels(index))
        {
            if ((!scan_config.channel || scan_config.channel == number) && region.limit(number).dbm)
                words[18 + count++] = frequency(index, number);
        }
        words[17] = count;
        uint end = 18 + count;
        if (!quiet)
        {
            words[end] = 2;
            words[end + 1] = 1;
            words[end + 2] = cast(uint)scan_config.ssid.length;
            (cast(ubyte*)(words.ptr + end + 3))[0 .. scan_config.ssid.length] = cast(const(ubyte)[])scan_config.ssid;
            end += 11;
        }
        words[end] = 3;
        words[end + 1] = 1;
        words[end + 2] = uint.max;
        words[end + 3] = 0xffff;
        found_count = 0;
        scan = Scan.running;
        scan_deadline = now + seconds(30);
        radio.command(Command.start_scan, words[0 .. end + 4]);
    }

    void end_scan()
    {
        if (scan < Scan.running)
            return;
        const cancelled = scan == Scan.stopping;
        scan = Scan.none;
        if (scan_joining)
            choose();
        else if (!cancelled)
            report(WifiEvent.scan_done);
    }

    void record(ref const Bss heard, byte rssi)
    {
        static immutable ubyte[6] any = 0;
        const name = heard.ssid[0 .. heard.ssid_length];
        if (scan_config.ssid.length && name != cast(const(ubyte)[])scan_config.ssid)
            return;
        if (scan_config.bssid != any && scan_config.bssid != heard.bssid)
            return;
        uint slot = found_count;
        foreach (i, ref known; found[0 .. found_count])
        {
            if (known.bssid == heard.bssid)
            {
                slot = cast(uint)i;
                if (!heard.ssid_length || heard.ssid[0] == 0)
                {
                    found_rssi[i] = rssi;
                    return;
                }
                break;
            }
        }
        if (slot == found.length)
        {
            foreach (i, strength; found_rssi)
            {
                if (slot == found.length ? strength < rssi : strength < found_rssi[slot])
                    slot = cast(uint)i;
            }
            if (slot == found.length)
                return;
        }
        else if (slot == found_count)
            ++found_count;
        found[slot] = heard;
        found_rssi[slot] = rssi;
    }

    size_t scan_results(WifiScanResult[] buffer)
    {
        size_t count;
        foreach (i, ref heard; found[0 .. found_count])
        {
            if (count == buffer.length)
                break;
            WifiScanResult result;
            result.bssid = heard.bssid;
            result.channel = heard.channel;
            result.rssi = found_rssi[i];
            result.band = index ? WifiBand._5ghz : WifiBand._2_4ghz;
            result.auth = heard.wpa2_psk ? heard.wpa3_psk ? WifiAuth.wpa2_wpa3_psk : WifiAuth.wpa2_psk : heard.wpa3_psk ? WifiAuth.wpa3_psk
                : heard.privacy ? WifiAuth.wpa_psk : WifiAuth.open;
            result.ssid_len = heard.ssid_length;
            result.ssid_buf[0 .. heard.ssid_length] = cast(const(char)[])heard.ssid[0 .. heard.ssid_length];
            buffer[count++] = result;
        }
        return count;
    }

    // ---- station ----

    bool configure_station(ref const WifiStaConfig cfg)
    {
        if (!runs_station || !cfg.ssid.length || cfg.ssid.length > 32 || cfg.password.length > 63 || cfg.pmf_required)
        {
            station_message = cfg.pmf_required ? "Protected management frames are not supported" : "Invalid network name or password";
            return false;
        }
        if (station != Station.idle && station != Station.leaving)
            abandon();
        const same = derived && network[0 .. network_length] == cast(const(ubyte)[])cfg.ssid && password[0 .. password_length] == cfg.password;
        network[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid;
        network_length = cast(ubyte)cfg.ssid.length;
        password[0 .. cfg.password.length] = cfg.password;
        password_length = cast(ubyte)cfg.password.length;
        wanted_bssid = cfg.bssid;
        WifiStaConfig kept;
        kept.ssid = cast(const(char)[])network[0 .. network_length];
        kept.password = password[0 .. password_length];
        kept.bssid = cfg.bssid;
        bool accepted;
        if (same && password_length)
        {
            const pmk = supplicant.pmk;
            accepted = supplicant.configure_precomputed(kept, pmk[]).succeeded;
        }
        else
        {
            derived = false;
            accepted = supplicant.configure_deferred(kept).succeeded;
        }
        if (!accepted)
            station_message = "Invalid network name or password";
        return accepted;
    }

    // Leaves without reporting, because the caller asked for it.
    void abandon()
    {
        join_wanted = false;
        report_loss = false;
        if (station != Station.idle && station != Station.leaving)
            leave_network();
    }

    void step_station(MonoTime now)
    {
        final switch (station)
        {
        case Station.idle:
            if (!join_wanted || !runs_station)
                return;
            join_wanted = false;
            report_loss = true;
            station_message = null;
            station = Station.deriving;
            return;

        case Station.deriving:
            if (!supplicant.pmk_step(64))
                return;
            derived = password_length != 0;
            if (scan != Scan.none)
                return;
            WifiScanConfig cfg;
            cfg.ssid = cast(const(char)[])network[0 .. network_length];
            cfg.bssid = wanted_bssid;
            cfg.channel = 0;
            station = Station.idle;
            if (!request_scan(cfg))
                return fail_station("Could not scan");
            scan_joining = true;
            station = Station.finding;
            return;

        case Station.finding:
            return;

        case Station.clearing:
            const elsewhere = ap_current != bss.channel || ap_width != station_width;
            if (links[ap_link] == Link.up && elsewhere)
                stop_ap();
            if (links_moving || (links[ap_link] == Link.up && elsewhere) || links[monitor_link] == Link.up)
                return;
            station = Station.starting;
            station_deadline = now + seconds(3);
            start_link(station_link, bss.channel, station_width, bss.ability.ht);
            return;

        case Station.starting:
            if (links[station_link] == Link.refused)
                return fail_station("Radio refused the channel");
            if (links[station_link] != Link.up)
                return expire_station(now, "Radio did not start the channel");
            channel = bss.channel;
            link_parameter(station_link, 3, bss.interval);
            link_parameter(station_link, 13, bss.dtim_period ? bss.dtim_period : 1);
            link_parameter(station_link, 7, index ? 2 : 1);
            peer_command(Command.create_peer, station_link, bss.bssid, 0);
            station = Station.mapping;
            station_deadline = now + seconds(3);
            return;

        case Station.mapping:
            if (!station_peers)
                return expire_station(now, "Radio did not accept the access point");
            station = Station.authenticating;
            attempts = 0;
            station_deadline = now;
            goto case Station.authenticating;

        case Station.authenticating:
        case Station.associating:
            if (now < station_deadline)
                return;
            if (attempts++ == 4)
                return fail_station(station == Station.authenticating ? "Authentication timed out" : "Association timed out");
            ubyte[256] frame = void;
            const size = station == Station.authenticating ? build_auth(frame[], bss.bssid, macs[station_link], bss.bssid, 1, 0)
                : put_abilities(frame[], build_assoc_request(frame[], macs[station_link], bss, password_length != 0), false, bss.ability);
            send_management(station_link, frame[0 .. size]);
            station_deadline = now + msecs(300);
            return;

        case Station.keying:
            return expire_station(now, "Key exchange timed out, check the password");

        case Station.connected:
            if (now - last_heard > seconds(6))
                fail_station("Access point stopped transmitting");
            return;

        case Station.leaving:
            if (links[station_link] == Link.stopping || station_peers)
            {
                if (now > station_deadline)
                    radio_fault("station did not stop");
                return;
            }
            station = Station.idle;
            if (report_loss)
            {
                report_loss = false;
                disconnected(station_message, failure);
            }
            return;
        }
    }

    void expire_station(MonoTime now, const(char)[] message)
    {
        if (now > station_deadline)
            fail_station(message);
    }

    void fail_station(const(char)[] message, ushort reason = 1)
    {
        log_info("wifi", "station ", index, ": ", message, " reason=", reason, " state=", cast(uint)station, " quiet=", (getTime() - last_heard).as!"msecs");
        station_message = message;
        failure = reason;
        leave_network();
    }

    void disconnected(const(char)[] message, int reason)
    {
        const info = WifiStaDisconnectInfo(reason, message);
        report(WifiEvent.sta_disconnected, &info);
    }

    void leave_network()
    {
        if (!running)
        {
            station = Station.idle;
            return;
        }
        if (station == Station.finding && scan_joining && scan != Scan.none)
        {
            scan_joining = false;
            stop_scan();
        }
        drop_windows(0);
        if (station >= Station.associating)
        {
            ubyte[32] frame = void;
            send_management(station_link, frame[0 .. build_leave(frame[], Subtype.deauth, bss.bssid, macs[station_link], bss.bssid, 3)]);
        }
        const active = links[station_link] == Link.up || links[station_link] == Link.starting;
        if (active)
            lower_link(station_link);
        if (station >= Station.mapping)
            remove_peer(station_link, bss.bssid);
        if (active)
            stop_link(station_link);
        else if (links[station_link] == Link.refused)
            links[station_link] = Link.down;
        supplicant.disconnected(3);
        station = Station.leaving;
        station_deadline = getTime() + seconds(3);
    }

    // Picks the strongest match that offers exactly the security that was configured.
    void choose()
    {
        scan_joining = false;
        if (station != Station.finding)
            return;
        int best = -1;
        bool unsuitable;
        foreach (i, ref heard; found[0 .. found_count])
        {
            if (password_length ? !heard.wpa2_psk || heard.pmf_required : heard.privacy)
            {
                unsuitable = true;
                continue;
            }
            if (!frequency(index, heard.channel) || !heard.interval || !heard.rate_count)
                continue;
            if (best < 0 || found_rssi[i] > found_rssi[best])
                best = cast(int)i;
        }
        if (best < 0)
            return fail_station(unsuitable ? "Network security does not match" : "Network not found");
        bss = found[best];
        station_rssi = found_rssi[best];
        station_width = fit_width(bss.channel, bss.ability.width < width_limit ? bss.ability.width : width_limit);
        station = Station.clearing;
    }

    void associated(ushort id)
    {
        association = id & 0x3fff;
        associate(station_link, bss.bssid, association, bss.capability, bss.rates[0 .. bss.rate_count], bss.ability, station_width, password_length != 0);
        raise_link(station_link, association, bss.bssid);
        heard = Heard.init;
        group_number = 0;
        group_changed = false;
        group_sequence = ushort.max;
        last_heard = getTime();
        station_deadline = last_heard + seconds(10);
        if (!password_length)
            return join_complete();
        station = Station.keying;
        supplicant.begin_association(macs[station_link], wpa2_psk_ccmp_rsn_ie[]);
        supplicant.associated(bss.bssid);
    }

    void join_complete()
    {
        authorise(station_link, bss.bssid);
        station = Station.connected;
        last_heard = getTime();
        report(WifiEvent.sta_connected);
    }

    // ---- access point ----

    bool configure_ap(ref const WifiApConfig cfg)
    {
        const secured = cfg.auth == WifiAuth.wpa2_psk;
        const number = cfg.channel ? cfg.channel : fixed_channel ? fixed_channel : index ? 36 : 1;
        if (!runs_ap || !cfg.ssid.length || cfg.ssid.length > 32 || (!secured && cfg.auth != WifiAuth.open))
            return false;
        if (secured && (cfg.password.length < 8 || cfg.password.length > 63))
            return false;
        if (!may_start(number))
        {
            log_warning("wifi", "radio ", index, " may not start an access point on channel ", number, region_known ? " in this country" : " until its country is set");
            return false;
        }
        if (secured && !authenticator.configure(cfg.password, cfg.ssid, macs[ap_link], wpa2_psk_ccmp_rsn_ie[]).succeeded)
            return false;
        ap_name[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid;
        ap_length = cast(ubyte)cfg.ssid.length;
        ap_channel = number;
        ap_secured = secured;
        ap_hidden = cfg.hidden;
        ap_isolated = cfg.client_isolation;
        max_clients = cfg.max_clients < wifi_max_ap_clients ? cfg.max_clients : wifi_max_ap_clients;
        ap_wanted = true;
        ap_restart = links[ap_link] != Link.down;
        ap_reported = false;
        return true;
    }

    void step_ap(MonoTime now)
    {
        bool leaving;
        foreach (i, ref client; clients)
        {
            step_client(client, now);
            leaving |= client.state != ClientState.free;
        }
        final switch (links[ap_link])
        {
        case Link.down:
            ap_restart = false;
            const joining = station >= Station.clearing && station != Station.connected;
            if (!ap_wanted || leaving || joining || scan != Scan.none || links_moving || links[monitor_link] == Link.up)
                return;
            ap_current = station == Station.connected ? bss.channel : ap_channel;
            ap_width = station == Station.connected ? station_width : fit_width(ap_channel, width_limit);
            // A channel that may not be started on is fine once the network being followed is there.
            if (needs_radar_check(ap_current) || (ap_secured && !authenticator.renew_group_key()))
            {
                ap_wanted = false;
                report(WifiEvent.ap_stopped);
                return;
            }
            group_installed = false;
            sleeping[] = 0;
            start_link(ap_link, ap_current, ap_width, true, ap_name[0 .. ap_length], ap_hidden);
            return;

        case Link.starting:
        case Link.stopping:
            return;

        case Link.refused:
            links[ap_link] = Link.down;
            ap_wanted = false;
            report(WifiEvent.ap_stopped);
            return;

        case Link.up:
            if (!ap_wanted || ap_restart)
                return stop_ap();
            if (!beacons_due)
            {
                beacons_due = true;
                channel = ap_current;
                link_parameter(ap_link, 7, index ? 2 : 1);
                raise_link(ap_link, 0, macs[ap_link]);
            }
            if (!ap_reported)
            {
                ap_reported = true;
                report(WifiEvent.ap_started);
            }
            if (ap_secured)
                authenticator.tick((now - MonoTime.init).as!"usecs");
            return;
        }
    }

    void stop_ap()
    {
        beacons_due = false;
        foreach (ref client; clients)
        {
            client.rejoin = false;
            dismiss(client);
        }
        lower_link(ap_link);
        stop_link(ap_link);
    }

    Client* find_client(scope const(ubyte)[] mac)
    {
        foreach (ref client; clients)
        {
            if (client.state != ClientState.free && client.mac[] == mac)
                return &client;
        }
        return null;
    }

    uint number_of(ref const Client client) const
        => cast(uint)(&client - clients.ptr) + 1;

    void step_client(ref Client client, MonoTime now)
    {
        if (client.state == ClientState.free || client.state == ClientState.open && !client.evict)
            return;
        if (client.state == ClientState.leaving)
        {
            if (client.response && !client.rejoin && now < client.deadline)
                return;
            if (client.peers)
            {
                if (now > client.deadline)
                    radio_fault("client did not leave");
                return;
            }
            // The firmware confirms with an unmap, so an address it never mapped just waits a moment.
            if (!client.unmapped && now + msecs(2900) < client.deadline)
                return;
            const again = client.rejoin && links[ap_link] == Link.up;
            if (again)
                admit(client);
            else
                client = Client.init;
            return;
        }
        if (client.evict || now > client.deadline)
            dismiss(client);
    }

    void admit(ref Client client)
    {
        client.state = ClientState.mapping;
        client.rejoin = client.evict = false;
        client.heard = Heard.init;
        client.response = 0;
        client.unheard = 0;
        client.deadline = getTime() + seconds(2);
        peer_command(Command.create_peer, ap_link, client.mac, 0);
    }

    void dismiss(ref Client client)
    {
        if (client.state == ClientState.free || client.state == ClientState.leaving)
            return;
        const was_open = client.state == ClientState.open;
        client.response = 0;
        client.unheard = 0;
        if (client.state >= ClientState.answering && !client.rejoin)
            client.response = cast(ushort)(send_away(client.mac, 1) + 1);
        drop_windows(number_of(client));
        authenticator.station_leave(client.mac);
        remove_peer(ap_link, client.mac);
        client.state = ClientState.leaving;
        client.evict = client.unmapped = false;
        client.deadline = getTime() + seconds(3);
        if (was_open)
            report(WifiEvent.ap_sta_disconnected, client.mac.ptr);
    }

    int send_away(ref const ubyte[6] mac, ushort reason)
    {
        ubyte[32] frame = void;
        return send_management(ap_link, frame[0 .. build_leave(frame[], Subtype.deauth, mac, macs[ap_link], macs[ap_link], reason)]);
    }

    // A client that missed being dismissed would otherwise go on sending into nothing.
    void turn_away(const(ubyte)[] frame)
    {
        const now = getTime();
        if (frame.length < 14 || frame[6] & 1 || now < next_refusal || find_client(frame[6 .. 12]))
            return;
        next_refusal = now + msecs(100);
        const ubyte[6] mac = frame[6 .. 12];
        send_away(mac, 7);
    }

    void answer(ref Client client)
    {
        associate(ap_link, client.mac, number_of(client), client.capability, client.rates[0 .. client.rate_count], client.ability, ap_width, ap_secured);
        client.state = ClientState.answering;
        client.deadline = getTime() + seconds(2);
        accept(client);
    }

    void accept(ref Client client)
    {
        const slot = respond(client.mac, client.again, 0, cast(ushort)number_of(client), client.ability);
        client.response = cast(ushort)(slot + 1);
    }

    int respond(ref const ubyte[6] to, bool again, ushort status, ushort id, Ability peer = Ability.init)
    {
        ubyte[256] frame = void;
        size_t size = build_assoc_response(frame[], again, to, macs[ap_link], ap_secured, index != 0, status, id);
        if (peer.ht || peer.wmm)
            size = put_abilities(frame[], size, true, peer);
        return send_management(ap_link, frame[0 .. size]);
    }

    void handle_association(scope const(ubyte)[] frame)
    {
        AssocRequest request;
        const ubyte[6] from = frame[10 .. 16];
        const again = frame[0] == Subtype.reassoc_request;
        if (!parse_assoc_request(frame, request) || request.ssid != ap_name[0 .. ap_length])
            return;
        if (ap_secured && !request.wpa2_psk)
        {
            respond(from, again, 43, 0);
            return;
        }
        auto client = find_client(from[]);
        if (client && (client.state == ClientState.mapping || client.state == ClientState.answering))
            return;
        // A client that tired of waiting asked twice, and the answer to its first request has reached it since.
        if (client && client.state == ClientState.keying && getTime() + msecs(9500) < client.deadline)
            return;
        if (!client)
        {
            uint used;
            foreach (ref candidate; clients)
            {
                if (candidate.state != ClientState.free)
                    ++used;
                else if (!client)
                    client = &candidate;
            }
            if (!client || used >= max_clients)
            {
                respond(from, again, 17, 0);
                return;
            }
            client.mac = from;
        }
        client.again = again;
        client.rates = request.rates;
        client.rate_count = request.rate_count;
        client.ability = request.ability;
        client.capability = request.capability;
        if (client.state == ClientState.free)
            return admit(*client);
        client.rejoin = true;
        dismiss(*client);
        client.rejoin = true;
    }

    void handle_ap_management(scope const(ubyte)[] frame)
    {
        const ubyte[6] from = frame[10 .. 16];
        ubyte[256] reply = void;
        if (frame[0] == Subtype.probe_request)
        {
            const name = cast(const(char)[])ap_name[0 .. ap_length];
            if (!matches_ap_probe(frame, name, ap_hidden) || radio.transmit_pending > 32)
                return;
            size_t size = build_beacon_head(reply[], macs[ap_link], name, ap_current, ap_secured);
            size += build_beacon_tail(reply[size .. $], ap_secured, index != 0);
            size = put_abilities(reply[], size, true, own);
            reply[0] = Subtype.probe_response;
            reply[4 .. 10] = from;
            send_management(ap_link, reply[0 .. size]);
            return;
        }
        if (frame[4 .. 10] != macs[ap_link] || frame[16 .. 22] != macs[ap_link] || from[0] & 1)
            return;
        switch (frame[0])
        {
        case Subtype.auth:
            if (frame.length < 30 || frame[26] != 1 || frame[27])
                return;
            const open_system = !frame[24] && !frame[25];
            const size = build_auth(reply[], from, macs[ap_link], macs[ap_link], 2, open_system ? 0 : 13);
            reply[24] = frame[24];
            reply[25] = frame[25];
            send_management(ap_link, reply[0 .. size]);
            break;
        case Subtype.assoc_request:
        case Subtype.reassoc_request:
            handle_association(frame);
            break;
        case Subtype.deauth:
        case Subtype.disassoc:
            if (auto client = find_client(from[]))
            {
                client.rejoin = false;
                client.evict = true;
            }
            break;
        default:
            break;
        }
    }

    void handle_station_management(scope const(ubyte)[] frame)
    {
        if (frame[4 .. 10] != macs[station_link])
        {
            // An access point that restarts dismisses everyone at once.
            if (!(frame[4] & 1) || (frame[0] != Subtype.deauth && frame[0] != Subtype.disassoc))
                return;
        }
        switch (frame[0])
        {
        case Subtype.auth:
            if (station != Station.authenticating || frame.length < 30 || frame[26] != 2)
                return;
            if (frame[28] | frame[29])
                return fail_station("Authentication refused", cast(ushort)(frame[28] | frame[29] << 8));
            station = Station.associating;
            attempts = 0;
            station_deadline = MonoTime.init;
            break;
        case Subtype.assoc_response:
            if (station != Station.associating || frame.length < 30)
                return;
            if (frame[26] | frame[27])
                return fail_station("Association refused", cast(ushort)(frame[26] | frame[27] << 8));
            associated(cast(ushort)(frame[28] | frame[29] << 8));
            break;
        case Subtype.deauth:
        case Subtype.disassoc:
            if (station >= Station.authenticating && station <= Station.connected && frame.length >= 26)
                fail_station(station == Station.keying ? "Key exchange refused, check the password" : "Dismissed by the access point", cast(ushort)(frame[24] | frame[25] << 8));
            break;
        default:
            break;
        }
    }

    void send_beacon(scope const(uint)[] words)
    {
        if (words.length >= 22 && words[20])
        {
            foreach (i, ref b; sleeping)
                b = cast(ubyte)(words[3 + i / 4] >> i % 4 * 8);
        }
        const group = words.length > 2 && words[2];
        ubyte[512] frame = void;
        size_t size = build_beacon_head(frame[], macs[ap_link], cast(const(char)[])ap_name[0 .. ap_hidden ? 0 : ap_length], ap_current, ap_secured);
        const number = beacons++ << 4;
        frame[22] = cast(ubyte)number;
        frame[23] = cast(ubyte)(number >> 8);
        const ubyte[7] traffic = [5, 5, 0, 1, group ? 1 : 0, sleeping[0], sleeping[1]];
        frame[size .. size + traffic.length] = traffic;
        size += traffic.length;
        size += build_beacon_tail(frame[size .. $], ap_secured, index != 0);
        size = put_abilities(frame[], size, true, own);
        radio.beacon(ap_link, frame[0 .. size], group);
    }

    // ---- monitor ----

    void step_monitor()
    {
        const wanted = opened && mode == WifiMode.monitor;
        const ubyte number = fixed_channel ? fixed_channel : index ? 36 : 1;
        final switch (links[monitor_link])
        {
        case Link.down:
            if (!wanted || links_moving || links[ap_link] == Link.up || links[station_link] == Link.up || station > Station.deriving || scan != Scan.none)
                return;
            if (!monitor_created)
                create_link(monitor_link, 4, macs[station_link]);
            monitor_created = true;
            monitor_channel = number;
            start_link(monitor_link, number, WifiBandwidth.bw_20mhz, false);
            return;
        case Link.up:
            if (!monitor_raised)
            {
                monitor_raised = true;
                channel = number;
                raise_link(monitor_link, 0, macs[station_link]);
            }
            if (!wanted || monitor_channel != number)
            {
                monitor_raised = false;
                lower_link(monitor_link);
                stop_link(monitor_link);
            }
            return;
        case Link.refused:
            links[monitor_link] = Link.down;
            fixed_channel = 0;
            return;
        case Link.starting:
        case Link.stopping:
            return;
        }
    }

    bool monitor_created, monitor_raised;
    ubyte monitor_channel;

    // ---- from the radio ----

    void handle_event(uint id, const(uint)[] words)
    {
        switch (id)
        {
        case 0x9000:
            if (words.length && words[0] & (2 | 0x10 | 0x40))
                end_scan();
            break;
        case 0x9004:
            if (words.length >= 4 && words[0] < links.length && links[words[0]] == Link.starting)
                links[words[0]] = words[3] ? Link.refused : Link.up;
            break;
        case 0x9007:
            if (words.length && words[0] < links.length && links[words[0]] == Link.stopping)
                links[words[0]] = Link.down;
            break;
        case 0x9008:
            if (words.length < 2)
                break;
            const mac = (cast(const(ubyte)*)words.ptr)[0 .. 6];
            if (auto client = find_client(mac))
                client.evict = true;
            else if (station == Station.connected && bss.bssid == mac)
                fail_station("Access point stopped answering");
            break;
        case 0x9009:
            if (beacons_due && words.length && words[0] & 1u << ap_link)
                send_beacon(words);
            break;
        case 0x900b:
            if (words.length > 7)
                handle_management(words);
            break;
        case 0x900e:
            if (words.length >= 2 && words[0] == station_link && words[1] == 2 && station == Station.connected)
                fail_station("Access point stopped transmitting");
            break;
        default:
            break;
        }
    }

    void handle_management(scope const(uint)[] words)
    {
        enum uint damaged = 1 | 8 | 0x10 | 0x20;
        ubyte[1024] copy = void;
        const available = (words.length - 7) * 4;
        size_t size = words[5] < available ? words[5] : available;
        if (words[6] & damaged || size < management_header)
            return;
        if (size > copy.length)
            size = copy.length;
        copy[0 .. size] = (cast(const(ubyte)*)(words.ptr + 7))[0 .. size];
        const frame = copy[0 .. size];
        // Management frames only, and nothing encrypted, because no peer is offered protection.
        if (frame[0] & 0x0f || frame[1] & 0x40)
            return;
        const rssi = cast(byte)(noise_floor + (words[1] < 95 ? words[1] : 95));
        if (frame[0] == Subtype.beacon || frame[0] == Subtype.probe_response)
        {
            Bss heard;
            if (scan >= Scan.running && parse_bss(frame, heard))
            {
                if (!heard.channel)
                    heard.channel = cast(ubyte)words[0];
                record(heard, rssi);
            }
            if (station >= Station.keying && station <= Station.connected && frame[16 .. 22] == bss.bssid)
            {
                last_heard = getTime();
                station_rssi = rssi;
            }
            return;
        }
        if (beacons_due)
            handle_ap_management(frame);
        if (station >= Station.authenticating && station <= Station.connected && frame[10 .. 16] == bss.bssid && frame[16 .. 22] == bss.bssid)
            handle_station_management(frame);
    }

    void handle_mapped(uint peer, uint link, const(ubyte)[] mac)
    {
        if (peer >= owners.length)
            return;
        if (link == ap_link)
        {
            auto client = find_client(mac);
            if (!client)
                return;
            const owner = cast(ubyte)number_of(*client);
            if (owners[peer] != owner)
                ++client.peers;
            owners[peer] = owner;
            if (client.state == ClientState.mapping)
                answer(*client);
        }
        else if (link == station_link && station >= Station.mapping && mac == bss.bssid)
        {
            if (owners[peer] != station_owner)
                ++station_peers;
            owners[peer] = station_owner;
        }
    }

    void handle_unmapped(uint peer)
    {
        if (peer >= owners.length)
            return;
        const owner = owners[peer];
        owners[peer] = 0;
        if (owner == station_owner)
            --station_peers;
        else if (owner)
        {
            auto client = &clients[owner - 1];
            client.unmapped = !--client.peers;
        }
    }

    void handle_sent(uint slot, uint status)
    {
        foreach (ref client; clients)
        {
            if (client.response != slot + 1)
                continue;
            client.response = 0;
            if (client.state == ClientState.leaving)
            {
                if (status && !client.rejoin && ++client.unheard < 4)
                    client.response = cast(ushort)(send_away(client.mac, 1) + 1);
                return;
            }
            if (client.state != ClientState.answering)
                continue;
            if (status)
            {
                // A busy channel loses acknowledgements, and dropping the client then would cost it the whole login.
                if (++client.unheard < 4)
                    accept(client);
                else
                    client.evict = true;
                return;
            }
            client.deadline = getTime() + seconds(10);
            if (!ap_secured)
                return welcome(client);
            client.state = ClientState.keying;
            if (!authenticator.station_join(client.mac))
                client.evict = true;
            return;
        }
    }

    void welcome(ref Client client)
    {
        client.state = ClientState.open;
        authorise(ap_link, client.mac);
        report(WifiEvent.ap_sta_connected, client.mac.ptr);
    }

    void handle_frame(ref const Received info, uint item)
    {
        const rssi = cast(byte)(noise_floor + (info.rssi < 95 ? info.rssi : 95));
        if (info.raw)
        {
            monitor_rssi = rssi;
            return radio.unpack(item, &take_raw);
        }
        const owner = !info.stranger && info.peer < owners.length ? owners[info.peer] : 0;
        if (!owner)
        {
            if (!info.group && links[ap_link] == Link.up && links[monitor_link] == Link.down)
                return radio.unpack(item, &turn_away);
            return radio.recycle(item);
        }
        passing = owner == station_owner ? 0 : owner;
        if (passing)
            clients[passing - 1].rssi = rssi;
        else
            station_rssi = rssi;
        if (info.tid == no_tid || info.group || !windows[passing][info.tid].active)
            return pass(info, item);
        if (!windows[passing][info.tid].offer(info.sequence, item, getTime(), &pass_held))
            radio.recycle(item);
        if (radio.receive_room < 128)
            give_back();
    }

    void handle_session(uint peer, uint tid, uint size)
    {
        const owner = peer < owners.length ? owners[peer] : 0;
        if (!owner || tid >= no_tid)
            return;
        passing = owner == station_owner ? 0 : owner;
        auto window = &windows[passing][tid];
        window.close(&pass_held);
        if (size)
            window.open(size);
    }

    void step_windows(MonoTime now)
    {
        if (!radio.held)
            return;
        foreach (i, ref peer; windows)
        {
            foreach (ref window; peer)
            {
                passing = cast(ubyte)i;
                if (window.held && now - window.since > msecs(100))
                    window.skip(now, &pass_held);
            }
        }
    }

    // The radio has to have somewhere to put the frames that the held ones wait for.
    void give_back()
    {
        const current = passing, now = getTime();
        foreach (i, ref peer; windows)
        {
            foreach (ref window; peer)
            {
                passing = cast(ubyte)i;
                while (window.held)
                    window.skip(now, &pass_held);
            }
        }
        passing = current;
    }

    void drop_windows(uint peer)
    {
        foreach (ref window; windows[peer])
            window.close(&radio.recycle);
    }

    void pass_held(uint item)
    {
        Received info;
        radio.describe(item, info);
        pass(info, item);
    }

    // Repeats and replays are judged once for the whole frame, in the order it takes its place.
    void pass(ref const Received info, uint item)
    {
        const secured = passing ? ap_secured : password_length != 0;
        auto last = passing ? &clients[passing - 1].heard : &heard;
        const group = !passing && info.group;
        if (repeated(info, group ? group_sequence : last.sequence[info.tid]))
            return radio.recycle(item);
        passing_plain = secured && info.encryption == unencrypted;
        if (secured && !passing_plain)
        {
            // A new group key counts from its own start, whenever the access point begins to use it.
            if (group && group_changed && info.packet_number <= group_number && info.packet_number > next_group_number)
            {
                group_number = next_group_number;
                group_changed = false;
            }
            auto number = group ? &group_number : &last.packet_number[info.tid];
            if (info.encryption != ccmp || info.packet_number <= *number)
                return radio.recycle(item);
            *number = info.packet_number;
        }
        radio.unpack(item, &take);
    }

    void take(const(ubyte)[] frame)
    {
        // Only the key exchange may arrive unencrypted.
        if (frame.length < 14 || (passing_plain && !is_key_frame(frame)))
            return;
        if (passing)
            receive_client(frame, clients[passing - 1]);
        else
            receive_station(frame);
    }

    void take_raw(const(ubyte)[] frame)
    {
        if (on_raw && links[monitor_link] == Link.up)
            on_raw(Wifi(index), frame, monitor_rssi, channel);
    }

    byte monitor_rssi;
    enum ubyte ccmp = 6, unencrypted = 7;

    static bool is_key_frame(scope const(ubyte)[] frame) => frame[12] == 0x88 && frame[13] == 0x8e;

    static bool repeated(ref const Received info, ref ushort last)
    {
        if (info.retry && info.sequence == last)
            return true;
        last = info.sequence;
        return false;
    }

    void receive_client(const(ubyte)[] frame, ref Client client)
    {
        if (frame[6 .. 12] != client.mac || client.state < ClientState.keying || client.state > ClientState.open)
            return;
        if (ap_secured && is_key_frame(frame))
        {
            if (frame[0 .. 6] == macs[ap_link])
                authenticator.handle_eapol(client.mac, frame[14 .. $]);
            return;
        }
        if (client.state != ClientState.open)
            return;
        // Frames between two clients pass through here, because the firmware leaves them to the host.
        if (frame[0] & 1)
        {
            if (!ap_isolated)
                radio.transmit(ap_link, frame, Encapsulation.ethernet);
        }
        else if (auto other = find_client(frame[0 .. 6]))
        {
            if (!ap_isolated)
                send(WifiVif.ap, frame);
            return;
        }
        if (on_receive)
            on_receive(Wifi(index), WifiVif.ap, frame);
    }

    void receive_station(const(ubyte)[] frame)
    {
        if (station != Station.keying && station != Station.connected)
            return;
        const group = (frame[0] & 1) != 0, secured = password_length != 0;
        if (frame[6 .. 12] == macs[station_link] || (!group && frame[0 .. 6] != macs[station_link]))
            return;
        last_heard = getTime();
        if (secured && is_key_frame(frame))
        {
            if (!group)
                supplicant.receive_eapol(frame[14 .. $]);
            return;
        }
        if (station == Station.connected && on_receive)
            on_receive(Wifi(index), WifiVif.sta, frame);
    }

    bool send(WifiVif vif, scope const(ubyte)[] frame)
    {
        if (!running || frame.length < 14)
            return false;
        if (vif == WifiVif.sta)
            return station == Station.connected && radio.transmit(station_link, frame, Encapsulation.ethernet, false, bss.ability.wmm ? traffic_class(frame) : 16) >= 0;
        if (!beacons_due)
            return false;
        if (frame[0] & 1)
        {
            foreach (ref client; clients)
            {
                if (client.state == ClientState.open)
                    return radio.transmit(ap_link, frame, Encapsulation.ethernet) >= 0;
            }
            return true;
        }
        const client = find_client(frame[0 .. 6]);
        // A bridge floods frames for stations that are not here; those are not losses.
        if (!client)
            return true;
        return client.state == ClientState.open && radio.transmit(ap_link, frame, Encapsulation.ethernet, false, client.ability.wmm ? traffic_class(frame) : 16) >= 0;
    }

    void radio_fault(string message)
    {
        log_error("wifi", "radio ", index, ": ", message, " links=", links[0], ",", links[1], ",", links[2], " peers=", station_peers);
        irq_line_disable(interrupt_line + index);
        radio.stop();
    }

    void report(WifiEvent event, const(void)* data = null)
    {
        if (on_event)
            on_event(Wifi(index), event, data);
    }
}

enum ubyte station_owner = 0xff;
enum uint interrupt_line = 32 + 168;

void first_interrupt(uint)
{
    _ports[0].radio.silence();
    wake();
}

void second_interrupt(uint)
{
    _ports[1].radio.silence();
    wake();
}

__gshared Port[num_wifi] _ports;
__gshared Port* _current;
__gshared WifiReadyCallback _ready;

void wake()
{
    if (_ready)
        _ready();
}

// The shared WPA code calls these without saying which radio it serves.
bool ap_send_key(const(ubyte)[6] sta, const(ubyte)[] payload)
{
    return _current.send_key_frame(ap_link, sta, payload, true);
}

bool ap_install_pair(const(ubyte)[6] sta, const(ubyte)[] key)
    => _current.install_key(ap_link, sta, 0, false, key);

// Installing a group key again would restart its packet numbers, so each one goes in once.
bool ap_install_group(const(ubyte)[6] sta, ubyte key_index, const(ubyte)[] key, const(ubyte)[] start)
{
    if (!_current.group_installed)
        _current.group_installed = _current.install_key(ap_link, _current.macs[ap_link], key_index, true, key);
    return _current.group_installed;
}

void ap_handshake(const(ubyte)[6] sta, bool success, ushort reason)
{
    auto client = _current.find_client(sta[]);
    if (!client)
        return;
    if (success)
        _current.welcome(*client);
    else
        client.evict = true;
}

bool station_send_key(const(ubyte)[] payload)
    => _current.send_key_frame(station_link, _current.bss.bssid, payload, _current.station != Station.connected);

bool station_install_pair(const(ubyte)[] key, const(ubyte)[] start)
    => _current.install_key(station_link, _current.bss.bssid, 0, false, key);

bool station_install_group(ubyte key_index, const(ubyte)[] key, const(ubyte)[] start)
{
    ulong first;
    foreach (i, b; start)
        first |= ulong(b) << i * 8;
    if (_current.station == Station.connected)
    {
        _current.next_group_number = first;
        _current.group_changed = true;
    }
    else
        _current.group_number = first;
    return _current.install_key(station_link, _current.bss.bssid, key_index, true, key);
}

bool station_handshake(ushort reason)
{
    if (_current.station == Station.connected && !reason)
        return true;
    if (reason)
        _current.fail_station(wpa_handshake_reason_message(reason), reason);
    else
        _current.join_complete();
    return true;
}

uint low(ref const ubyte[6] mac) => mac[0] | mac[1] << 8 | mac[2] << 16 | mac[3] << 24;
uint high(ref const ubyte[6] mac) => mac[4] | mac[5] << 8;

const(ubyte)[] channels(uint port)
{
    static immutable ubyte[13] lower = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13];
    static immutable ubyte[24] upper = [36, 40, 44, 48, 52, 56, 60, 64, 100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140, 149, 153, 157, 161, 165];
    return port ? upper[] : lower[];
}

uint common_streams(ref const Ability peer, bool fast) pure
    => peer.vht && fast ? (peer.vht_receive & 0xc) == 0xc ? 1 : 2 : peer.ht_rates[1] ? 2 : 1;

// The priority bits of an IP or VLAN header, which WMM takes as they are.
uint traffic_class(scope const(ubyte)[] frame) pure
{
    if (frame.length < 16)
        return 0;
    const type = frame[12] << 8 | frame[13];
    return type == 0x0800 ? frame[15] >> 5 : type == 0x86dd ? (frame[14] & 0xf) >> 1 : type == 0x8100 ? frame[14] >> 5 : 0;
}

bool needs_radar_check(uint number) => number >= 52 && number <= 144;

// Zero for a channel that this radio does not have.
uint frequency(uint port, uint number)
{
    foreach (known; channels(port))
    {
        if (known == number)
            return port ? 5000 + number * 5 : 2407 + number * 5;
    }
    return 0;
}
