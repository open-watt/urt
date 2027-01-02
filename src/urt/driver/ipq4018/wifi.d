module urt.driver.ipq4018.wifi;

version (IPQ4018):

import urt.driver.ipq4018.firmware : board_data_length;
import urt.driver.ipq4018.link : build_scan, ScanWords;
import urt.driver.ipq4018.radio : above_noise, num_radios, radio_links, RadioBoot, RadioImages, RadioSink;
import urt.driver.irq : irq_handler_set, irq_line_disable, irq_line_enable, irq_line_set_priority;
import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.wifi;
import urt.driver.wifi_radio;
import urt.log;

nothrow @nogc:

enum uint num_wifi = num_radios;
enum wifi_api = WifiApi.radio;
alias WifiRadio = QualcommRadio;
enum ushort wifi_default_ap_clients = wifi_max_ap_clients;
enum wifi_has_four_address = true;
// The firmware takes 512 peers on each radio beside its own links, and the access point that the station joins is one. The access points share the rest.
enum ushort wifi_max_ap_clients = 511;
// The firmware has sixteen links for each radio, and the station and the monitor take one each.
enum ubyte wifi_max_aps = radio_links - 2;
enum ubyte wifi_max_aps_beside_sta = wifi_max_aps;
enum bool wifi_supports_apsta = true;
enum bool wifi_ap_follows_sta_channel = true;
enum bool wifi_selects_width = true;
enum bool wifi_selects_country = true;

// The board supplies its radio firmware and factory data before a radio opens. The memory must stay valid.
void wifi_hw_set_images(ubyte port, RadioImages images)
{
    _radios[port].images = images;
}

ubyte wifi_hw_supported_bands(ubyte port) pure
    => cast(ubyte)(1 << (port ? WifiBand._5ghz : WifiBand._2_4ghz));

void wifi_hw_set_ready_callback(WifiReadyCallback callback)
{
    _ready = callback;
    if (callback)
        callback();
}

ref QualcommRadio wifi_radio(uint index)
    => _radios[index];

// Qualcomm's firmware picks the rates, bundles frames, keeps them for sleeping clients and asks for each beacon.
struct QualcommRadio
{
nothrow @nogc:

    enum uint access_points = radio_links - 2, peers = 528;
    enum ubyte streams = 2;
    enum ushort clients = wifi_max_ap_clients;

    RadioBoot boot;
    alias boot this;

    RadioImages images;
    RadioEvents events;
    const(WifiRegion)* region;
    WifiBandwidth width_limit;
    bool region_known;
    ubyte index, power;
    Beacon[radio_links] beacons;

    bool running() const
        => boot.step == RadioBoot.Step.running;
    bool crowded() const
        => boot.receive_room < 128;

    bool open(ref const RadioSettings settings, RadioEvents reports)
    {
        if (!reusable || !images.firmware.length || images.board.length != board_data_length || images.calibration.length != board_data_length)
            return false;
        events = reports;
        index = settings.index;
        region = settings.region;
        region_known = settings.region_known;
        width_limit = settings.width_limit;
        set_power(settings.power);
        return true;
    }

    // The station keeps the factory address, and the others get locally administered ones.
    ubyte[6] address(uint link) const
    {
        ubyte[6] mac = images.calibration[6 .. 12];
        if (link != station_link)
            mac[0] = cast(ubyte)((mac[0] | 2) ^ link << 2);
        return mac;
    }

    void set_power(int dbm)
    {
        power = cast(ubyte)(2 * (dbm <= 0 ? default_power : dbm > highest_power ? highest_power : dbm));
        if (running)
            radio_parameter(index ? 4 : 3, power);
    }

    bool start()
    {
        foreach (ref b; beacons)
            b = Beacon.init;
        return boot.start(index, images, RadioSink(&handle_event, events.received, events.session, &handle_sent, &handle_mapped, events.peer_removed));
    }

    void describe(uint item, ref Received info)
    {
        boot.describe(item, info);
    }

    void stop()
    {
        mute();
        boot.stop();
    }

    uint advance()
    {
        const before = running;
        // What arrives from here on raises the interrupt again once it is armed.
        if (before)
            boot.acknowledge();
        const timer = GenericTimer.from_cpu();
        const delay = boot.advance(timer);
        if (running)
        {
            if (!before)
                prepare();
            boot.arm();
        }
        else if (before)
            mute();
        return delay;
    }

    void prepare()
    {
        irq_handler_set(interrupt_line + index, index ? &second_interrupt : &first_interrupt);
        irq_line_set_priority(interrupt_line + index, 0xa0);
        irq_line_enable(interrupt_line + index);
        static immutable uint[2][7] settings = [[1, 3], [2, 3], [34, 1], [10, 1], [35, 0], [37, 1], [13, 320]];
        foreach (ref setting; settings)
            radio_parameter(setting[0], setting[1]);
        radio_parameter(index ? 4 : 3, power);
        // Smallest and largest contention window, wait, and longest turn in microseconds, for each access class.
        static immutable uint[24] access = [15, 1023, 3, 0, 0, 0, 15, 1023, 7, 0, 0, 0, 7, 15, 2, 3008, 0, 0, 3, 7, 2, 1504, 0, 0];
        command(Command.access_parameters, access);

        if (region_known)
        {
            // The radio adds its own limits for each regulator, from its calibration.
            static immutable uint[2][3] codes = [[0x3a, 0x10], [0x37, 0x30], [0x87, 0x40]];
            const code = codes[region.regulator];
            const uint[6] words = [code[0], code[0], code[0], code[1], code[1], 0];
            command(Command.set_region, words);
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
        command(Command.scan_channels, list[0 .. 1 + i * 6]);
    }

    Ability ability() const
    {
        const uint ht = ht_ability, vht = vht_ability;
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

    void create_link(uint link)
    {
        const mac = address(link);
        const uint[5] words = [link, link == station_link ? 2 : link == monitor_link ? 4 : 1, 0, low(mac), high(mac)];
        command(Command.create, words);
        if (link == station_link)
            prepare_station();
        else if (is_ap(link))
            prepare_ap(link, mac);
    }

    void prepare_station()
    {
        link_parameter(station_link, 34, streams);
        link_parameter(station_link, 50, 2);
        const uint[2] awake = [station_link, 0];
        command(Command.power_save, awake);
    }

    void prepare_ap(uint link, ref const ubyte[6] mac)
    {
        peer_command(Command.create_peer, link, mac, 0);
        static immutable uint[2][7] settings = [[3, 100], [13, 1], [40, 60], [41, 90], [42, 120], [34, streams], [50, 2]];
        foreach (ref setting; settings)
            link_parameter(link, setting[0], setting[1]);
        // Nobody acknowledges a broadcast, so they go at the slowest rate: 1 Mbps, or 6 at 5 GHz.
        const uint slowest = index ? 0x03 : 0x43;
        link_parameter(link, 35, slowest);
        link_parameter(link, 36, slowest);
    }

    void start_link(uint link, ref const LinkSettings settings)
    {
        uint[32] words = 0;
        words[0] = frequency(index, settings.number);
        words[1] = words[0] + (settings.centre - settings.number) * 5;
        words[3] = !settings.modern ? index ? 0 : 1 : settings.width == WifiBandwidth.bw_80mhz ? 10 : (settings.width == WifiBandwidth.bw_40mhz ? 6 : 4) + (index ? 0 : 1);
        const most = conducted(settings.limit);
        words[4] = most << 8 | most << 16;
        words[5] = most << 8;
        words[6] = link;
        if (is_ap(link))
        {
            words[8] = settings.interval;
            words[9] = settings.dtim_period;
            words[10] = settings.hidden ? 1 : 0;
        }
        words[11] = cast(uint)settings.name.length;
        (cast(ubyte*)(words.ptr + 12))[0 .. settings.name.length] = settings.name[];
        if (link == station_link)
        {
            _interval = settings.interval;
            _dtim_period = settings.dtim_period;
        }
        else if (is_ap(link))
            beacons[link].sleeping[] = 0;
        command(Command.start, words);
    }

    // Takes effect only on a started link.
    void settle(uint link)
    {
        if (link == station_link)
        {
            link_parameter(link, 3, _interval);
            link_parameter(link, 13, _dtim_period);
        }
        if (link != monitor_link)
            link_parameter(link, 7, index ? 2 : 1);
    }

    void stop_link(uint link)
    {
        const uint[1] words = [link];
        command(Command.stop, words);
    }

    void raise_link(uint link, uint id, ref const ubyte[6] mac)
    {
        const uint[4] words = [link, id, low(mac), high(mac)];
        if (is_ap(link))
            beacons[link].running = true;
        command(Command.up, words);
    }

    void lower_link(uint link)
    {
        if (is_ap(link))
            beacons[link].running = false;
        const uint[1] words = [link];
        command(Command.down, words);
    }

    void set_beacon(uint link, scope const(ubyte)[] frame, size_t tim)
    {
        auto b = &beacons[link];
        assert(frame.length <= b.frame.length, "beacon too long");
        b.frame[0 .. frame.length] = frame[];
        b.length = cast(ushort)frame.length;
        b.tim = cast(ushort)tim;
    }

    void add_peer(uint link, ref const ubyte[6] mac)
    {
        peer_command(Command.create_peer, link, mac, 0);
    }

    void remove_peer(uint link, ref const ubyte[6] mac)
    {
        peer_command(Command.flush_peer, link, mac, ~(1u << 17));
        peer_command(Command.delete_peer, link, mac, 0);
    }

    void set_peer(uint link, ref const ubyte[6] mac, uint id, uint capability, scope const(ubyte)[] rates, ref const Ability peer, WifiBandwidth width, bool secured)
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
        command(Command.associate_peer, words);
    }

    void authorise(uint link, ref const ubyte[6] mac)
    {
        const uint[5] words = [link, low(mac), high(mac), 3, 1];
        command(Command.peer_parameter, words);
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
        return command(Command.install_key, words);
    }

    bool start_scan(ref const WifiScanConfig config)
    {
        ScanWords words = 0;
        const length = build_scan(words, index, *region, config);
        return length && command(Command.start_scan, words[0 .. length]);
    }

    void stop_scan()
    {
        const uint[4] words = [0xa001, 0xa001, 0, station_link];
        command(Command.stop_scan, words);
    }

private:
    ushort _interval, _dtim_period;

    void mute()
    {
        irq_line_disable(interrupt_line + index);
    }

    // Half dBm, as the firmware counts it.
    uint ceiling(uint number) const
    {
        return conducted(region.limit(number).dbm);
    }

    uint conducted(uint limit) const
    {
        const most = limit > antenna_gain ? limit - antenna_gain : 0;
        return 2 * (most < highest_power ? most : highest_power);
    }

    void radio_parameter(uint id, uint value)
    {
        const uint[2] words = [id, value];
        command(Command.radio_parameter, words);
    }

    void link_parameter(uint link, uint id, uint value)
    {
        const uint[3] words = [link, id, value];
        command(Command.link_parameter, words);
    }

    void peer_command(Command id, uint link, ref const ubyte[6] mac, uint value)
    {
        const uint[4] words = [link, low(mac), high(mac), value];
        command(id, words[0 .. id == Command.delete_peer ? 3 : 4]);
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

    void handle_event(uint id, const(uint)[] words)
    {
        switch (id)
        {
        case 0x9000:
            if (words.length >= 2 && words[0] & (2 | 0x10 | 0x40))
            {
                const complete = words[0] == 2 && words[1] == 0;
                if (!complete)
                    log_info("wifi", "radio ", index, " ended a scan early, event ", words[0], " reason ", words[1]);
                events.scan_done(complete);
            }
            break;
        case 0x9004:
            if (words.length < 4)
                break;
            if (!words[3] && words[0] < radio_links)
                settle(words[0]);
            events.link_started(words[0], !words[3]);
            break;
        case 0x9007:
            if (words.length)
                events.link_stopped(words[0]);
            break;
        case 0x9008:
            if (words.length >= 2)
                events.peer_lost((cast(const(ubyte)*)words.ptr)[0 .. 6]);
            break;
        case 0x9009:
            // One block for each link that is due, in link order.
            enum size_t block = 26;
            size_t at = 1;
            foreach (uint link; 0 .. words.length ? 32 : 0)
            {
                if (!(words[0] & 1u << link))
                    continue;
                const end = at + block < words.length ? at + block : words.length;
                if (link < radio_links && beacons[link].running)
                    send_beacon(link, at < end ? words[at .. end] : null);
                at += block;
            }
            break;
        case 0x900b:
            if (words.length > 7)
                handle_management(words);
            break;
        case 0x900e:
            if (words.length >= 2 && words[1] == 2)
                events.beacons_lost(words[0]);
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
        events.management(copy[0 .. size], above_noise(words[1]), cast(ubyte)words[0]);
    }

    // The words say which clients of this access point sleep while the radio holds frames for them.
    void send_beacon(uint link, scope const(uint)[] words)
    {
        auto b = &beacons[link];
        if (words.length >= 21 && words[19])
        {
            foreach (i, ref s; b.sleeping)
                s = cast(ubyte)(words[2 + i / 4] >> i % 4 * 8);
        }
        const group = words.length > 1 && words[1];
        ubyte[512] frame = void;
        static assert(Beacon.frame.length + 5 + Beacon.sleeping.length <= frame.length);
        frame[0 .. b.tim] = b.frame[0 .. b.tim];
        const number = b.count++ << 4;
        frame[22] = cast(ubyte)number;
        frame[23] = cast(ubyte)(number >> 8);
        size_t last = b.sleeping.length;
        while (last > 1 && !b.sleeping[last - 1])
            --last;
        size_t size = b.tim;
        const ubyte[5] traffic = [5, cast(ubyte)(3 + last), 0, 1, group ? 1 : 0];
        frame[size .. size + 5] = traffic;
        frame[size + 5 .. size + 5 + last] = b.sleeping[0 .. last];
        size += 5 + last;
        const after = b.frame[b.tim + 6 .. b.length];
        frame[size .. size + after.length] = after;
        boot.beacon(link, frame[0 .. size + after.length], group);
    }

    void handle_mapped(uint peer, uint link, const(ubyte)[] mac)
    {
        events.peer_added(link, mac, peer, true);
    }

    void handle_sent(uint slot, uint status)
    {
        events.sent(slot, status == 0);
    }
}

private:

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

struct Beacon
{
    ubyte[432] frame;
    ushort length, tim;
    bool running;
    ubyte[QualcommRadio.clients / 8 + 1] sleeping;
    uint count;
}

enum uint interrupt_line = 32 + 168;

void first_interrupt(uint)
{
    _radios[0].silence();
    wake();
}

void second_interrupt(uint)
{
    _radios[1].silence();
    wake();
}

static assert(__traits(isZeroInit, QualcommRadio), "the radio state would be stored in the image");
__gshared QualcommRadio[num_wifi] _radios;
__gshared WifiReadyCallback _ready;

void wake()
{
    if (_ready)
        _ready();
}

uint low(ref const ubyte[6] mac)
    => mac[0] | mac[1] << 8 | mac[2] << 16 | mac[3] << 24;
uint high(ref const ubyte[6] mac)
    => mac[4] | mac[5] << 8;


unittest
{
    static immutable ubyte[board_data_length] fixture = 1;
    static assert(check_radio!QualcommRadio);
    foreach (ubyte i; 0 .. num_wifi)
    {
        auto radio = &wifi_radio(i);
        const settings = RadioSettings(i, 0, WifiBandwidth.bw_20mhz, false, null);
        assert(!radio.open(settings, RadioEvents.init));
        wifi_hw_set_images(i, RadioImages(fixture[], fixture[], fixture[]));
        assert(radio.open(settings, RadioEvents.init) && radio.settled);
        assert(radio.address(station_link) != radio.address(first_ap_link));
        wifi_hw_set_images(i, RadioImages.init);
    }
}
