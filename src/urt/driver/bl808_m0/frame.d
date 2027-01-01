// Conversion between Ethernet and 802.11 data frames, for radios without firmware that does it.
module urt.driver.bl808_m0.frame;

nothrow @nogc:


enum size_t longest_data_header = 32;
enum size_t snap_length = 8;

enum Path : ubyte
{
    to_ap = 1,
    from_ap = 2,
    four_address = 3,
}

// Only four-address frames take their receiver from the caller. The others find it in the Ethernet header or are for the access point.
// The sequence number, duration and encryption header are left to the radio.
size_t put_data_header(ref ubyte[longest_data_header] dst, Path path, scope const(ubyte)[] ethernet, ref const ubyte[6] transmitter, ref const ubyte[6] ap_or_receiver, bool secured, int tid = -1) pure
{
    const to = ethernet[0 .. 6], from = ethernet[6 .. 12];
    dst[0] = tid < 0 ? 0x08 : 0x88;
    dst[1] = cast(ubyte)(path | (secured ? 0x40 : 0));
    dst[2 .. 4] = 0;
    dst[4 .. 10] = path == Path.from_ap ? to : ap_or_receiver[];
    dst[10 .. 16] = transmitter;
    dst[16 .. 22] = path == Path.from_ap ? from : to;
    dst[22 .. 24] = 0;
    size_t length = 24;
    if (path == Path.four_address)
    {
        dst[24 .. 30] = from;
        length = 30;
    }
    if (tid >= 0)
    {
        dst[length] = cast(ubyte)(tid & 7);
        dst[length + 1] = 0;
        length += 2;
    }
    return length;
}

// What goes between the 802.11 header and the payload that follows the Ethernet header. Older frames carry a length there and need nothing.
size_t put_snap(ref ubyte[snap_length] dst, scope const(ubyte)[] ethernet) pure
{
    const type = ethernet[12] << 8 | ethernet[13];
    if (type < 0x600)
        return 0;
    dst[0 .. 6] = is_tunnelled(type) ? tunnel_header : snap_header;
    dst[6 .. 8] = ethernet[12 .. 14];
    return snap_length;
}

// Zero if this is not a whole data frame with something in it.
size_t data_header_length(scope const(ubyte)[] frame) pure
{
    if (frame.length < 24 || (frame[0] & 0x0f) != 0x08 || frame[0] & 0x70)
        return 0;
    size_t length = (frame[1] & 3) == Path.four_address ? 30 : 24;
    if (frame[0] & 0x80)
        length += frame[1] & 0x80 ? 6 : 2;
    return frame.length > length ? length : 0;
}

// Writes the Ethernet header over the end of the 802.11 one. The payload starts after any encryption header, and must not be an A-MSDU.
ubyte[] to_ethernet(return ubyte[] frame, size_t payload) pure
{
    const path = frame[1] & 3;
    if (!path || payload < (path == Path.four_address ? 30 : 24) || frame.length < payload + snap_length)
        return null;
    ubyte[12] addresses = void;
    addresses[0 .. 6] = path == Path.from_ap ? frame[4 .. 10] : frame[16 .. 22];
    addresses[6 .. 12] = path == Path.to_ap ? frame[10 .. 16] : path == Path.from_ap ? frame[16 .. 22] : frame[24 .. 30];

    const header = frame[payload .. payload + 6];
    const type = frame[payload + 6] << 8 | frame[payload + 7];
    size_t start = payload - 14;
    if (type >= 0x600 && (header == tunnel_header || (header == snap_header && !is_tunnelled(type))))
        start = payload - 6;
    else
    {
        const length = frame.length - payload;
        if (length >= 0x600)
            return null;
        frame[payload - 2] = cast(ubyte)(length >> 8);
        frame[payload - 1] = cast(ubyte)length;
    }
    frame[start .. start + 12] = addresses;
    return frame[start .. $];
}


// Takes the next packet out of an A-MSDU and returns it as an Ethernet frame, or null at the end. Rest starts as what follows any encryption header.
ubyte[] next_packet(ref ubyte[] rest) pure
{
    if (rest.length < 14)
        return null;
    const size_t length = rest[12] << 8 | rest[13], end = 14 + length;
    // An ordinary packet passed off as an A-MSDU has a SNAP header where the receiver should be.
    if (!length || end > rest.length || rest[0 .. 6] == snap_header)
        return null;
    ubyte[] packet = rest[0 .. end];
    const padded = (end + 3) & ~size_t(3);
    rest = rest[padded < rest.length ? padded : rest.length .. $];
    if (length < snap_length)
        return packet;
    const type = packet[20] << 8 | packet[21];
    if (type < 0x600 || !(packet[14 .. 20] == tunnel_header || (packet[14 .. 20] == snap_header && !is_tunnelled(type))))
        return packet;
    const ubyte[12] addresses = packet[0 .. 12];
    packet[8 .. 20] = addresses;
    return packet[8 .. $];
}


private:

immutable ubyte[6] snap_header = [0xaa, 0xaa, 3, 0, 0, 0], tunnel_header = [0xaa, 0xaa, 3, 0, 0, 0xf8];

// AppleTalk address resolution and IPX were carried both ways, so these two say which was meant.
bool is_tunnelled(uint type) pure
    => type == 0x80f3 || type == 0x8137;


unittest
{
    const ubyte[6] ap = [2, 0, 0, 0, 0, 1], station = [2, 0, 0, 0, 0, 2], far = [2, 0, 0, 0, 0, 3], near = [2, 0, 0, 0, 0, 4];
    foreach (ushort type; [0x0800, 0x0806, 0x80f3, 0x8137, 0x888e, 50])
    foreach (path; [Path.to_ap, Path.from_ap, Path.four_address])
    foreach (tid; [-1, 6])
    foreach (encryption; [0, 8])
    {
        ubyte[64] ethernet;
        foreach (i, ref b; ethernet)
            b = cast(ubyte)(i * 7);
        ethernet[0 .. 6] = path == Path.from_ap ? station : far;
        ethernet[6 .. 12] = path == Path.to_ap ? station : near;
        ethernet[12] = cast(ubyte)(type >> 8);
        ethernet[13] = cast(ubyte)type;

        ubyte[128] air;
        ubyte[longest_data_header] header;
        ubyte[snap_length] snap;
        const sender = path == Path.from_ap ? ap : station;
        const length = put_data_header(header, path, ethernet[], sender, ap, encryption != 0, tid);
        const extra = put_snap(snap, ethernet[]);
        assert(extra == (type < 0x600 ? 0 : 8));
        size_t end = length;
        air[0 .. length] = header[0 .. length];
        assert(header[1] == (path | (encryption ? 0x40 : 0)) && header[10 .. 16] == sender);
        assert(header[4 .. 10] == (path == Path.from_ap ? station : ap));
        assert(tid < 0 || header[length - 2] == tid);
        end += encryption;
        air[end .. end + extra] = snap[0 .. extra];
        end += extra;
        air[end .. end + 50] = ethernet[14 .. $];
        end += 50;

        assert(data_header_length(air[0 .. end]) == length);
        assert(to_ethernet(air[0 .. end], length + encryption) == ethernet);
    }

    static immutable ubyte[8] snap_ipv4 = [0xaa, 0xaa, 3, 0, 0, 0, 8, 0];
    ubyte[72] bundle;
    bundle[0 .. 12] = 1;
    bundle[13] = 11;
    bundle[14 .. 22] = snap_ipv4;
    bundle[22 .. 25] = 5;
    bundle[28 .. 40] = 2;
    bundle[41] = 20;
    bundle[42 .. 62] = 9;
    ubyte[] rest = bundle[];
    const first = next_packet(rest);
    assert(first.length == 17 && first[0 .. 12] == bundle[8 .. 20] && first[0] == 1 && first[12] == 8 && first[13] == 0 && first[14] == 5);
    const second = next_packet(rest);
    assert(second.length == 34 && second[0] == 2 && second[13] == 20 && second[33] == 9);
    assert(!next_packet(rest));
    bundle[0 .. 6] = snap_header;
    bundle[13] = 11;
    rest = bundle[];
    assert(!next_packet(rest));

    ubyte[40] frame;
    frame[0] = 0x48;
    assert(!data_header_length(frame));
    frame[0] = 0x80;
    assert(!data_header_length(frame));
    frame[0] = 0x88;
    frame[1] = 0x81;
    assert(data_header_length(frame) == 30);
    foreach (size; 0 .. 31)
        assert(!data_header_length(frame[0 .. size]));
    assert(!to_ethernet(frame[0 .. 37], 30) && to_ethernet(frame[], 30).length == 24);
}
