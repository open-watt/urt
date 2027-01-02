// The radio firmware's commands and events, per Linux's ath11k wmi.c.
module urt.driver.ipq6010.wmi;

nothrow @nogc:

enum WmiStep : ubyte { off, described, ready, failed }

enum WmiCommand : uint
{
    initialise = 1,
    start_scan = 0x3001,
    stop_scan = 0x3002,
    scan_channels = 0x3003,
    radio_parameter = 0x4003,
    create_link = 0x5001,
    start_link = 0x5003,
    raise_link = 0x5005,
    stop_link = 0x5006,
    lower_link = 0x5007,
    link_parameter = 0x5008,
    install_key = 0x5009,
    access_parameters = 0x500d,
    create_peer = 0x6001,
    delete_peer = 0x6002,
    flush_peer = 0x6003,
    peer_parameter = 0x6004,
    associate_peer = 0x6005,
    receive_queue = 0x6013,
    beacon = 0x7003,
    send_management = 0x7008,
    power_save = 0x9001,
}

enum WmiEvent : uint
{
    service_ready = 1,
    ready = 2,
    service_available = 3,
    scan = 0x3001,
    capabilities = 0x4009,
    capabilities_2 = 0x4022,
    link_started = 0x5001,
    link_stopped = 0x5002,
    peer_lost = 0x6001,
    management = 0x7001,
    management_sent = 0x7006,
    roam = 0xb001,
}

struct WmiRadio
{
    ubyte id, phy;
    ubyte bands;            // 1: 2.4 GHz, 2: 5 GHz
    ubyte transmit_chains, receive_chains;
    ushort first_mhz, last_mhz;
    uint ht, vht;           // what it can do, in the firmware's own bits
}

// What the firmware says about itself while it starts.
struct Wmi
{
nothrow @nogc:

    WmiStep step;
    uint status;
    uint mode = uint.max;
    uint radio_count;
    WmiRadio[2] radios;
    ubyte[6] address;

    // Takes an event. Returns its id, with `message` cut down to the contents.
    uint receive(ref const(ubyte)[] message)
    {
        if (message.length < 4)
            return 0;
        const id = word(message, 0) & 0xff_ffff;
        message = message[4 .. $];
        switch (id)
        {
            case WmiEvent.service_ready, WmiEvent.service_available, WmiEvent.capabilities:
                read(message);
                break;
            case WmiEvent.ready:
                read(message);
                step = status ? WmiStep.failed : WmiStep.ready;
                break;
            default:
                break;
        }
        if (step == WmiStep.off && id == (_more ? WmiEvent.capabilities_2 : WmiEvent.capabilities))
            step = radio_count ? WmiStep.described : WmiStep.failed;
        return id;
    }

    // Writes the command that sets the radios up. Returns its length.
    size_t initialise(ubyte[] command) const
    {
        auto w = Writer(command);
        w.put(WmiCommand.initialise);
        w.begin(Tag.initialise, 7);             // the version of the interface, then the number of memory chunks
        w.skip(7);
        w.begin(Tag.configuration, settings.length);
        foreach (i, value; settings)
            w.put(i == Setting.flags ? 1 << 18 | 1 << 5 : i == Setting.transmit_chains || i == Setting.receive_chains ? (1 << _chains) - 1 : value);
        w.begin(Tag.array, 0);                  // memory chunks
        w.begin(Tag.set_mode, 3);
        w.put(0);
        w.put(mode);
        w.put(radio_count);
        w.begin(Tag.array, radio_count * 4);
        foreach (ref r; radios[0 .. radio_count])
        {
            w.begin(Tag.radio_band, 3);
            w.put(r.id);
            w.put(r.first_mhz);
            w.put(r.last_mhz);
        }
        return w.at;
    }


private:

    uint _chains;
    bool _more;             // a second event about capabilities follows the first

    void read(const(ubyte)[] parts)
    {
        while (parts.length >= 4)
        {
            const header = word(parts, 0), length = header & 0xffff;
            if (length > parts.length - 4)
                return;
            read(header >> 16, parts[4 .. 4 + length]);
            parts = parts[4 + length .. $];
        }
    }

    void read(uint tag, const(ubyte)[] part)
    {
        switch (tag)
        {
            case Tag.array:
                read(part);
                break;
            case Tag.service_ready:
                _chains = word(part, 9);
                break;
            case Tag.service_available:
                _more = word(part, 0) == 128 && word(part, 3) >> 28 & 1;
                break;
            case Tag.mode:
                static immutable ubyte[6] ranks = [5, 1, 4, 3, 0, 2];
                const offered = word(part, 0);
                if (offered < ranks.length && (mode >= ranks.length || ranks[offered] < ranks[mode]))
                    mode = offered;
                break;
            case Tag.radio:
                if (word(part, 0) != mode || radio_count == radios.length)
                    break;
                const bands = word(part, 4) & 3, chains = bands & 2 ? 20 : 12;
                radios[radio_count++] = WmiRadio(cast(ubyte)word(part, 1), cast(ubyte)word(part, 2), cast(ubyte)bands, cast(ubyte)word(part, chains), cast(ubyte)word(part, chains + 1), 0, 0, word(part, chains - 5), bands & 2 ? word(part, 16) : 0);
                break;
            case Tag.range:
                foreach (ref r; radios[0 .. radio_count])
                {
                    if (r.phy != word(part, 0))
                        continue;
                    r.first_mhz = cast(ushort)word(part, r.bands & 1 ? 6 : 8);
                    r.last_mhz = cast(ushort)word(part, r.bands & 2 ? 9 : 7);
                }
                break;
            case Tag.ready:
                if (part.length >= 36)
                    address = part[24 .. 30];
                status = part.length >= 36 ? word(part, 8) : uint.max;
                break;
            default:
                break;
        }
    }
}


package:

enum Tag : uint
{
    numbers = 16,
    bytes = 17,
    array = 18,
    fixed_array = 19,
    service_ready = 32,
    ready = 35,
    scan_event = 36,
    link_started = 40,
    link_stopped = 41,
    peer_lost = 43,
    management = 44,
    roam = 48,
    initialise = 74,
    configuration = 75,
    start_scan = 77,
    stop_scan = 78,
    scan_channels = 79,
    channel = 80,
    radio_parameter = 82,
    access_class = 84,
    create_link = 86,
    start_link = 88,
    raise_link = 92,
    stop_link = 93,
    lower_link = 94,
    link_parameter = 95,
    install_key = 96,
    create_peer = 97,
    delete_peer = 98,
    flush_peer = 99,
    peer_parameter = 100,
    associate_peer = 101,
    vht_rates = 102,
    beacon = 103,
    beacon_information = 105,
    power_save = 108,
    access_parameters = 199,
    link_streams = 411,
    send_management = 422,
    management_sent = 423,
    set_mode = 515,
    radio = 528,
    mode = 529,
    range = 531,
    receive_queue = 549,
    service_available = 559,
    radio_band = 587,
}

struct Writer
{
nothrow @nogc:

    ubyte[] memory;
    size_t at;

    void put(uint value)
    {
        foreach (i; 0 .. 4)
            memory[at + i] = cast(ubyte)(value >> i * 8);
        at += 4;
    }

    void put(ref const ubyte[6] address)
    {
        memory[at .. at + 6] = address[];
        memory[at + 6 .. at + 8] = 0;
        at += 8;
    }

    void put(scope const(uint)[] values)
    {
        foreach (value; values)
            put(value);
    }

    // A part that ends on a whole word.
    void put(Tag tag, scope const(ubyte)[] bytes)
    {
        const words = (bytes.length + 3) / 4;
        begin(tag, words);
        skip(words);
        memory[at - words * 4 .. at - words * 4 + bytes.length] = bytes[];
    }

    void begin(Tag tag, size_t words)
    {
        put(tag << 16 | cast(uint)words * 4);
    }

    void skip(size_t words)
    {
        foreach (i; 0 .. words)
            put(0);
    }
}

// Zero if the firmware's version of the structure ends before it.
uint word(const(ubyte)[] data, size_t index)
{
    const at = index * 4;
    return at + 4 > data.length ? 0 : data[at] | data[at + 1] << 8 | data[at + 2] << 16 | data[at + 3] << 24;
}

// The contents of the first part with this tag, or null.
const(ubyte)[] find(const(ubyte)[] parts, Tag tag)
{
    while (parts.length >= 4)
    {
        const header = word(parts, 0), length = header & 0xffff;
        if (length > parts.length - 4)
            break;
        if (header >> 16 == tag)
            return parts[4 .. 4 + length];
        parts = parts[4 + length .. $];
    }
    return null;
}


private:

enum Setting : uint { transmit_chains = 7, receive_chains = 8, flags = 43 }

enum uint networks = 2 * 17, peers = 2 * (512 + 17);

// The same numbers as Linux.
static immutable ushort[72] settings = [
    0: networks,
    1: peers,
    2: 4,                   // offloaded peers
    3: 4,                   // and their reorder buffers
    4: 2,                   // keys per peer
    5: 2 * peers + 4 * 17 + 8, // traffic ids
    6: 16,                  // address table skid
    9: 100, 100, 100, 40,   // receive timeouts
    13: 1,                  // received frames keep their 802.11 header
    14: 4,                  // scans waiting
    15: 3, 3, 8,            // beacon miss and roaming
    18: 12, 64, 2,          // multicast
    21: 1024,               // debug log
    22: 32,                 // four-address entries
    23: 1,                  // DMA burst
    25: 1,
    27: 3,
    28: 2500,               // frames waiting to be sent
    32: networks,           // beacons
    56: 1,                  // second version of peer events
    58: 2, 1000,            // target wake time: radios, stations
    67: 1 << 9,             // the firmware counts down to the next DTIM
    70: 2, 8,               // multiple-network beacons
];


unittest
{
    ubyte[512] memory;

    Wmi w;
    auto e = Writer(memory[]);
    e.put(WmiEvent.service_ready);
    e.begin(Tag.service_ready, 10);
    e.skip(9);
    e.put(2);
    const(ubyte)[] message = memory[0 .. e.at];
    assert(w.receive(message) == WmiEvent.service_ready && message.length == 44 && w.step == WmiStep.off);

    e = Writer(memory[]);
    e.put(WmiEvent.service_available);
    e.put(0x022f_0014);
    e.put(128);
    e.skip(2);
    e.put(1 << 28);
    e.put(0);
    message = memory[0 .. e.at];
    w.receive(message);

    // One radio for both bands, or one for each.
    e = Writer(memory[]);
    e.put(WmiEvent.capabilities);
    e.begin(Tag.array, 2 * 4);
    foreach (mode; 0 .. 2)
    {
        e.begin(Tag.mode, 3);
        e.put(mode);
        e.skip(2);
    }
    e.begin(Tag.array, 3 * 23);
    foreach (i; 0 .. 3)
    {
        e.begin(Tag.radio, 22);
        e.put(i ? 1 : 0);
        e.put(i ? i : 1);
        e.put(i == 2);
        e.put(0);
        e.put(3 - i);
        e.skip(7);
        e.put(3);
        e.put(3);
        e.skip(6);
        e.put(1);
        e.put(3);
    }
    e.begin(Tag.array, 2 * 11);
    foreach (i; 0 .. 2)
    {
        e.begin(Tag.range, 10);
        e.put(i);
        e.skip(5);
        e.put(i ? 2312 : 0);
        e.put(i ? 2732 : 0);
        e.put(i ? 0 : 4920);
        e.put(i ? 0 : 6100);
    }
    message = memory[0 .. e.at];
    w.receive(message);
    assert(w.step == WmiStep.off && w.mode == 1 && w.radio_count == 2);
    assert(w.radios[0] == WmiRadio(1, 0, 2, 1, 3, 4920, 6100) && w.radios[1] == WmiRadio(2, 1, 1, 3, 3, 2312, 2732));
    e = Writer(memory[]);
    e.put(WmiEvent.capabilities_2);
    message = memory[0 .. e.at];
    w.receive(message);
    assert(w.step == WmiStep.described);

    const length = w.initialise(memory[]);
    assert(length == 4 + 32 + 4 + 288 + 4 + 16 + 4 + 32);
    const(ubyte)[] command = memory[0 .. length];
    assert(word(command, 1) == (74 << 16 | 28) && word(command, 9) == (75 << 16 | 288));
    assert(word(command, 10) == 34 && word(command, 15) == 2192 && word(command, 17) == 3 && word(command, 53) == 0x4_0020);
    assert(word(command, 82) == 18 << 16 && word(command, 83) == (515 << 16 | 12) && word(command, 85) == 1 && word(command, 86) == 2);
    assert(word(command, 87) == (18 << 16 | 32) && word(command, 88) == (587 << 16 | 12) && word(command, 95) == 2732);

    e = Writer(memory[]);
    e.put(WmiEvent.ready);
    e.begin(Tag.ready, 9);
    e.skip(6);
    e.put(0x3322_1102);
    e.put(0x5544);
    e.put(0);
    message = memory[0 .. e.at];
    w.receive(message);
    static immutable ubyte[6] address = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55];
    assert(w.step == WmiStep.ready && w.address == address);
}
