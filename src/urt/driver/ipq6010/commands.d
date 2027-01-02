// Commands for a running radio and the events that answer them, per Linux's ath11k wmi.c and mac.c.
module urt.driver.ipq6010.commands;

import urt.driver.ipq6010.wmi;
import urt.driver.qualcomm.peer : PeerDescription;
import urt.driver.qualcomm.scan;
import urt.driver.wifi : WifiBandwidth, WifiScanConfig;
import urt.driver.wifi_radio : channels, frequency, high_channels, LinkSettings, low_channels, needs_radar_check, WifiRegion;

nothrow @nogc:

enum LinkKind : uint { access_point = 1, station = 2, monitor = 4 }

enum ScanEvent : uint { completed = 1 << 1, dequeued = 1 << 4, failed = 1 << 6 }

// Each function writes one command and returns its length.

size_t create_link(ubyte[] command, ref const WmiRadio radio, uint link, LinkKind kind, ref const ubyte[6] address)
{
    auto w = Writer(command);
    w.put(WmiCommand.create_link);
    w.begin(Tag.create_link, 9);
    w.put(link);
    w.put(kind);
    w.put(0);
    w.put(address);
    w.put(2);
    w.put(radio.id);
    w.skip(2);
    w.begin(Tag.array, 2 * 4);
    foreach (band; 0 .. 2)
    {
        const used = (radio.bands & 1 << band) != 0;
        w.begin(Tag.link_streams, 3);
        w.put(band);
        w.put(used ? count(radio.transmit_chains) : 0);
        w.put(used ? count(radio.receive_chains) : 0);
    }
    return w.at;
}

// `antenna_gain` is in dBm and comes off what the region allows.
size_t scan_channels(ubyte[] command, ref const WmiRadio radio, ref const WifiRegion region, uint antenna_gain)
{
    enum uint passive = 1 << 7, radar = 1 << 10, he_rates = 1 << 17;
    const high = (radio.bands & 2) != 0;
    uint number_of;
    foreach (number; channels(high))
        number_of += region.limit(number).dbm != 0;

    auto w = Writer(command);
    w.put(WmiCommand.scan_channels);
    w.begin(Tag.scan_channels, 3);
    w.put(number_of);
    w.put(0);
    w.put(radio.id);
    w.begin(Tag.array, number_of * 7);
    foreach (number; channels(high))
    {
        const limit = region.limit(number);
        if (!limit.dbm)
            continue;
        const mhz = frequency(high, number), power = limit.dbm > antenna_gain ? 2 * (limit.dbm - antenna_gain) : 0;
        w.begin(Tag.channel, 6);
        w.put(mhz);
        w.put(mhz);
        w.put(0);
        w.put(he_rates | (high ? 0 : 1) | (needs_radar_check(number) ? passive | radar : limit.quiet ? passive : 0));
        w.put(power << 8 | power << 16);
        w.put(power << 8);
    }
    return w.at;
}

// Returns zero if there is nothing to scan.
size_t start_scan(ubyte[] command, ref const WmiRadio radio, uint link, ref const WifiRegion region, ref const WifiScanConfig config)
{
    const high = (radio.bands & 2) != 0;
    uint[high_channels.length] list = void;
    static assert(low_channels.length <= list.length);
    const frequencies = scan_frequencies(list[], high, region, config);
    if (!frequencies || config.ssid.length > 32)
        return 0;
    const names = config.passive ? 0 : 1;

    auto w = Writer(command);
    w.put(WmiCommand.start_scan);
    w.begin(Tag.start_scan, 39);
    foreach (value; scan_settings(link, high, ScanEvent.completed | ScanEvent.dequeued | ScanEvent.failed, config))
        w.put(value);
    w.put(frequencies);
    w.put(1);
    w.put(names);
    w.skip(20);
    w.begin(Tag.numbers, frequencies);
    foreach (mhz; list[0 .. frequencies])
        w.put(mhz);
    w.begin(Tag.fixed_array, names * 9);
    if (names)
    {
        w.put(cast(uint)config.ssid.length);
        w.skip(8);
        command[w.at - 32 .. w.at - 32 + config.ssid.length] = cast(const(ubyte)[])config.ssid;
    }
    static immutable ubyte[6] everyone = 0xff;
    w.begin(Tag.fixed_array, 2);
    w.put(everyone);
    w.begin(Tag.bytes, 0);
    return w.at;
}

size_t stop_scan(ubyte[] command, ref const WmiRadio radio, uint link)
{
    const uint[5] values = [scan_id, scan_id, 0, link, radio.id];
    return simple(command, WmiCommand.stop_scan, Tag.stop_scan, values);
}

size_t radio_parameter(ubyte[] command, ref const WmiRadio radio, uint id, uint value)
{
    const uint[3] values = [radio.id, id, value];
    return simple(command, WmiCommand.radio_parameter, Tag.radio_parameter, values);
}

size_t link_parameter(ubyte[] command, uint link, uint id, uint value)
{
    const uint[3] values = [link, id, value];
    return simple(command, WmiCommand.link_parameter, Tag.link_parameter, values);
}

// Smallest and largest contention window, wait, and longest turn in microseconds, for each access class.
size_t access_parameters(ubyte[] command, uint link, scope const(uint[4])[] classes)
{
    auto w = Writer(command);
    w.put(WmiCommand.access_parameters);
    w.begin(Tag.access_parameters, 2 + 4 * 7);
    w.put(link);
    foreach (ref c; classes[0 .. 4])
    {
        w.begin(Tag.access_class, 6);
        w.put(c[]);
        w.skip(2);
    }
    w.put(0);
    return w.at;
}

// `power` is in half dBm.
size_t start_link(ubyte[] command, ref const WmiRadio radio, uint link, ref const LinkSettings settings, uint power)
{
    enum uint hidden = 1, ldpc = 1 << 3;
    const high = (radio.bands & 2) != 0;
    const mhz = frequency(high, settings.number);
    const mode = !settings.modern ? high ? 0 : 1 : settings.width == WifiBandwidth.bw_80mhz ? 10 : (settings.width == WifiBandwidth.bw_40mhz ? 6 : 4) + (high ? 0 : 1);
    auto w = Writer(command);
    w.put(WmiCommand.start_link);
    w.begin(Tag.start_link, 26);
    w.put(link);
    w.put(0);
    w.put(settings.interval);
    w.put(settings.dtim_period);
    w.put(ldpc | (settings.hidden ? hidden : 0));
    w.put(cast(uint)settings.name.length);
    w.skip(8);
    command[w.at - 32 .. w.at - 32 + settings.name.length] = settings.name[];
    w.skip(4);
    w.put(count(radio.transmit_chains));
    w.put(count(radio.receive_chains));
    w.skip(6);
    w.begin(Tag.channel, 6);
    w.put(mhz);
    w.put(mhz + (settings.centre - settings.number) * 5);
    w.put(0);
    w.put(mode | (settings.centre > settings.number && settings.width == WifiBandwidth.bw_40mhz ? 1 << 6 : 0) | (needs_radar_check(settings.number) ? 1 << 10 : 0));
    w.put(power << 8 | power << 16);
    w.put(power << 8);
    w.begin(Tag.array, 0);
    return w.at;
}

size_t stop_link(ubyte[] command, uint link)
{
    const uint[1] values = [link];
    return simple(command, WmiCommand.stop_link, Tag.stop_link, values);
}

size_t raise_link(ubyte[] command, uint link, uint id, ref const ubyte[6] mac)
{
    auto w = Writer(command);
    w.put(WmiCommand.raise_link);
    w.begin(Tag.raise_link, 8);
    w.put(link);
    w.put(id);
    w.put(mac);
    w.skip(4);
    return w.at;
}

size_t lower_link(ubyte[] command, uint link)
{
    const uint[1] values = [link];
    return simple(command, WmiCommand.lower_link, Tag.lower_link, values);
}

// A station that never sleeps hears everything at once.
size_t stay_awake(ubyte[] command, uint link)
{
    const uint[2] values = [link, 0];
    return simple(command, WmiCommand.power_save, Tag.power_save, values);
}

size_t create_peer(ubyte[] command, uint link, ref const ubyte[6] mac)
{
    const uint[1] kind = [0];
    return peer_command(command, WmiCommand.create_peer, Tag.create_peer, link, mac, kind);
}

size_t delete_peer(ubyte[] command, uint link, ref const ubyte[6] mac)
    => peer_command(command, WmiCommand.delete_peer, Tag.delete_peer, link, mac, null);

size_t flush_peer(ubyte[] command, uint link, ref const ubyte[6] mac)
{
    const uint[1] classes = [~(1u << 17)];
    return peer_command(command, WmiCommand.flush_peer, Tag.flush_peer, link, mac, classes);
}

size_t authorise_peer(ubyte[] command, uint link, ref const ubyte[6] mac)
{
    const uint[2] values = [3, 1];
    return peer_command(command, WmiCommand.peer_parameter, Tag.peer_parameter, link, mac, values);
}

size_t route_peer(ubyte[] command, uint link, ref const ubyte[6] mac, uint id, uint value)
{
    const uint[2] values = [id, value];
    return peer_command(command, WmiCommand.peer_parameter, Tag.peer_parameter, link, mac, values);
}

// Tells the radio where the state of a receive queue is, which prepare_queue() has filled in.
size_t receive_queue(ubyte[] command, uint link, ref const ubyte[6] mac, uint tid, uint queue, uint window)
{
    const uint[6] values = [tid, queue, 0, tid, 1, window];
    return peer_command(command, WmiCommand.receive_queue, Tag.receive_queue, link, mac, values);
}

size_t associate_peer(ubyte[] command, ref const PeerDescription peer)
{
    auto w = Writer(command);
    w.put(WmiCommand.associate_peer);
    w.begin(Tag.associate_peer, 40);
    w.put(peer.words[]);
    w.put(peer.stream_count);
    w.put(peer.vht_caps);
    w.put(peer.mode);
    w.skip(2);
    w.put(peer.legacy_count);
    w.put(peer.ht_count);
    w.skip(21);
    w.put(Tag.bytes, peer.legacy[0 .. peer.legacy_count]);
    w.put(Tag.bytes, peer.ht[0 .. peer.ht_count]);
    w.begin(Tag.vht_rates, 5);
    w.put(peer.vht_rates[]);
    w.put(0);
    w.begin(Tag.array, 0);
    return w.at;
}

// A CCMP key.
size_t install_key(ubyte[] command, uint link, ref const ubyte[6] mac, uint index, bool group, ref const ubyte[16] key)
{
    enum uint ccmp = 4;
    auto w = Writer(command);
    w.put(WmiCommand.install_key);
    w.begin(Tag.install_key, 25);
    w.put(link);
    w.put(mac);
    w.put(index);
    w.put(group ? 1 : 0);
    w.put(ccmp);
    w.skip(14);
    w.put(key.length);
    w.skip(4);
    w.put(Tag.bytes, key[]);
    return w.at;
}

// The firmware sends the beacon itself from now on. The traffic map that it fills in starts at `tim`.
size_t set_beacon(ubyte[] command, uint link, scope const(ubyte)[] frame, size_t tim)
{
    auto w = Writer(command);
    w.put(WmiCommand.beacon);
    w.begin(Tag.beacon, 13);
    w.put(link);
    w.put(cast(uint)tim);
    w.put(cast(uint)frame.length);
    w.skip(10);
    w.begin(Tag.beacon_information, 2);
    w.skip(2);
    w.put(Tag.bytes, frame);
    return w.at;
}

// `memory` is the address of the frame, which has to stay there until the firmware reports the slot.
size_t send_management(ubyte[] command, uint link, uint slot, uint memory, scope const(ubyte)[] frame)
{
    auto w = Writer(command);
    w.put(WmiCommand.send_management);
    w.begin(Tag.send_management, 8);
    w.put(link);
    w.put(slot);
    w.put(0);
    w.put(memory);
    w.put(0);
    w.put(cast(uint)frame.length);
    const head = frame.length < 64 ? frame.length : 64;
    w.put(cast(uint)head);
    w.put(0);
    w.put(Tag.bytes, frame[0 .. head]);
    return w.at;
}

// Events. Each takes the contents that Wmi.receive() left.

// True if the scan is over. `complete` tells whether it visited every channel.
bool scan_over(const(ubyte)[] event, out bool complete)
{
    const part = find(event, Tag.scan_event);
    const kind = word(part, 0);
    complete = kind == ScanEvent.completed && !word(part, 1);
    return (kind & (ScanEvent.completed | ScanEvent.dequeued | ScanEvent.failed)) != 0;
}

// Returns the management frame without its checksum, or null if it arrived damaged. `level` counts up from the noise floor.
const(ubyte)[] management_frame(const(ubyte)[] event, out ubyte channel, out uint level)
{
    enum uint damaged = 1 | 8 | 0x10 | 0x20;
    const part = find(event, Tag.management);
    const frame = find(event, Tag.bytes);
    const length = word(part, 4);
    if (!part.length || word(part, 5) & damaged || length > frame.length)
        return null;
    channel = cast(ubyte)word(part, 0);
    level = word(part, 1);
    return frame[0 .. length];
}


private:

size_t simple(ubyte[] command, WmiCommand id, Tag tag, scope const(uint)[] values)
{
    auto w = Writer(command);
    w.put(id);
    w.begin(tag, values.length);
    w.put(values);
    return w.at;
}

size_t peer_command(ubyte[] command, WmiCommand id, Tag tag, uint link, ref const ubyte[6] mac, scope const(uint)[] values)
{
    auto w = Writer(command);
    w.put(id);
    w.begin(tag, 3 + values.length);
    w.put(link);
    w.put(mac);
    w.put(values);
    return w.at;
}

uint count(ubyte chains)
{
    uint found;
    foreach (i; 0 .. 8)
        found += chains >> i & 1;
    return found;
}


unittest
{
    static immutable ubyte[6] address = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55];
    static immutable WifiRegion region = WifiRegion(limits: 20);
    const radio = WmiRadio(2, 1, 1, 3, 3, 2312, 2732);
    ubyte[1024] memory;
    const(ubyte)[] command = memory[];

    assert(create_link(memory[], radio, 18, LinkKind.station, address) == 4 + 40 + 4 + 32);
    assert(word(command, 0) == 0x5001 && word(command, 1) == (86 << 16 | 36) && word(command, 2) == 18 && word(command, 3) == 2);
    assert(word(command, 5) == 0x3322_1102 && word(command, 6) == 0x5544 && word(command, 8) == 2);
    assert(word(command, 12) == (411 << 16 | 12) && word(command, 14) == 2 && word(command, 18) == 0);

    assert(scan_channels(memory[], radio, region, 4) == 4 + 16 + 4 + 13 * 28);
    assert(word(command, 2) == 13 && word(command, 4) == 2 && word(command, 5) == (18 << 16 | 13 * 28));
    assert(word(command, 7) == 2412 && word(command, 10) == 0x2_0001 && word(command, 11) == 0x20_2000 && word(command, 12) == 0x2000);

    WifiScanConfig config;
    config.ssid = "lab";
    config.channel = 6;
    const length = start_scan(memory[], radio, 18, region, config);
    assert(length == 4 + 160 + 8 + 40 + 12 + 4);
    assert(word(command, 1) == (77 << 16 | 156) && word(command, 4) == 18 && word(command, 18) == 1 && word(command, 20) == 1);
    assert(word(command, 41) == (16 << 16 | 4) && word(command, 42) == 2437 && word(command, 43) == (19 << 16 | 36));
    assert(word(command, 44) == 3 && command[180 .. 183] == cast(const(ubyte)[])"lab" && word(command, 54) == uint.max && word(command, 55) == 0xffff);
    config.channel = 36;
    assert(!start_scan(memory[], radio, 18, region, config));

    static immutable uint[4][4] classes = [[15, 1023, 3, 0], [15, 1023, 7, 0], [7, 15, 2, 3008], [3, 7, 2, 1504]];
    assert(access_parameters(memory[], 18, classes[]) == 8 + 30 * 4 && word(command, 3) == (84 << 16 | 24) && word(command, 28) == 1504);

    LinkSettings settings;
    settings.number = 36;
    settings.centre = 42;
    settings.interval = 100;
    settings.dtim_period = 1;
    settings.width = WifiBandwidth.bw_80mhz;
    settings.modern = true;
    settings.name = cast(const(ubyte)[])"lab";
    const upper = WmiRadio(1, 0, 2, 3, 3, 4920, 6100);
    assert(start_link(memory[], upper, 2, settings, 40) == 8 + 26 * 4 + 28 + 4);
    assert(word(command, 1) == (88 << 16 | 104) && word(command, 7) == 3 && command[32 .. 35] == settings.name && word(command, 20) == 2);
    assert(word(command, 28) == (80 << 16 | 24) && word(command, 29) == 5180 && word(command, 30) == 5210 && word(command, 32) == 10);

    assert(raise_link(memory[], 2, 1, address) == 40 && word(command, 4) == 0x3322_1102);
    assert(receive_queue(memory[], 2, address, 5, 0x5000_0080, 64) == 8 + 9 * 4 && word(command, 5) == 5 && word(command, 6) == 0x5000_0080);

    import urt.driver.wifi_radio : Ability;
    static immutable ubyte[5] rates = [12, 18, 24, 36, 48];
    Ability ability;
    ability.ht = true;
    const peer = PeerDescription(2, true, address, 1, 0x11, rates[], ability, WifiBandwidth.bw_20mhz, true);
    assert(associate_peer(memory[], peer) == 8 + 160 + 12 + 12 + 24 + 4);
    assert(word(command, 4) == 2 && word(command, 14) == 1 && word(command, 16) == 4 && word(command, 19) == 5 && word(command, 20) == 8);
    assert(word(command, 42) == (17 << 16 | 8) && command[172] == 12 && word(command, 48) == (102 << 16 | 20));

    static immutable ubyte[16] key = 0x5a;
    assert(install_key(memory[], 2, address, 1, true, key) == 8 + 100 + 20 && word(command, 5) == 1 && word(command, 7) == 4 && word(command, 22) == 16);
    assert(word(command, 27) == (17 << 16 | 16) && word(command, 28) == 0x5a5a_5a5a);

    static immutable ubyte[70] frame = 7;
    assert(set_beacon(memory[], 2, frame[], 40) == 8 + 52 + 12 + 4 + 72 && word(command, 3) == 40 && word(command, 18) == (17 << 16 | 72));
    assert(send_management(memory[], 2, 9, 0x5000_0000, frame[]) == 8 + 32 + 4 + 64 && word(command, 7) == 70 && word(command, 8) == 64);

    bool complete;
    auto e = Writer(memory[]);
    e.begin(Tag.scan_event, 7);
    e.put(ScanEvent.completed);
    e.skip(6);
    assert(scan_over(command[0 .. e.at], complete) && complete);

    ubyte channel;
    uint level;
    e = Writer(memory[]);
    e.begin(Tag.management, 17);
    e.put(11);
    e.put(40);
    e.skip(2);
    e.put(6);
    e.skip(12);
    e.begin(Tag.bytes, 2);
    e.put(address);
    assert(management_frame(command[0 .. e.at], channel, level) == address && channel == 11 && level == 40);
    memory[4 + 5 * 4] = 1;
    assert(!management_frame(command[0 .. e.at], channel, level).ptr);
}
