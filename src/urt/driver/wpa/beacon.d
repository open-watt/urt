module urt.driver.wpa.beacon;

import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie;

nothrow @nogc:


// 1, 2, 5.5 and 11 basic, then 6, 9, 12 and 18. In 5 GHz: 6 to 54, with 6, 12 and 24 basic.
ref immutable(ubyte[8]) beacon_rates(ubyte channel) pure
{
    static immutable ubyte[8] low = [0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24];
    static immutable ubyte[8] high = [0x8c, 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c];
    return channel > 14 ? high : low;
}

// 24, 36, 48 and 54, which 2.4 GHz has no room for in the first list.
static immutable ubyte[4] beacon_extended_rates = [0x30, 0x48, 0x60, 0x6c];

// Beacon head: mgmt header + fixed params + the IEs that precede the
// (kernel-inserted) TIM.
size_t build_beacon_head(bool dual_band = false)(ubyte[] dst, const(ubyte)[6] ap_mac, const(char)[] ssid, ubyte channel, bool privacy)
{
    immutable ubyte band = dual_band ? channel : 1;
    size_t p;
    // 802.11 management header (24 bytes)
    dst[p++] = 0x80; dst[p++] = 0x00;           // frame control: mgmt / beacon
    dst[p++] = 0x00; dst[p++] = 0x00;           // duration
    dst[p .. p + 6] = 0xFF; p += 6;             // addr1 = broadcast
    dst[p .. p + 6] = ap_mac[]; p += 6;         // addr2 = SA = AP
    dst[p .. p + 6] = ap_mac[]; p += 6;         // addr3 = BSSID = AP
    dst[p++] = 0x00; dst[p++] = 0x00;           // sequence control
    // fixed beacon parameters
    dst[p .. p + 8] = 0; p += 8;                // timestamp (set by hw)
    dst[p++] = 0x64; dst[p++] = 0x00;           // beacon interval = 100 TU
    ushort cap = band > 14 ? 0x0001 : 0x0001 | 0x0020; // ESS, and ShortPreamble where there is DSSS
    if (privacy) cap |= 0x0010;                 // Privacy
    dst[p++] = cap & 0xff; dst[p++] = (cap >> 8) & 0xff;
    // SSID IE
    dst[p++] = 0;
    dst[p++] = cast(ubyte)ssid.length;
    dst[p .. p + ssid.length] = cast(const(ubyte)[])ssid; p += ssid.length;
    const rates = beacon_rates(band);
    dst[p++] = 1; dst[p++] = rates.length;
    dst[p .. p + rates.length] = rates[]; p += rates.length;
    // DS parameter set IE (current channel)
    dst[p++] = 3; dst[p++] = 1; dst[p++] = channel;
    return p;
}

// Beacon tail: IEs that follow the TIM. ERP + extended rates + (RSN).
size_t build_beacon_tail(ubyte[] dst, bool secured, ubyte channel = 1)
{
    size_t p;
    if (channel <= 14)
    {
        // ERP IE
        dst[p++] = 42; dst[p++] = 1; dst[p++] = 0x00;
        // Extended supported rates IE
        alias ext = beacon_extended_rates;
        dst[p++] = 50; dst[p++] = ext.length;
        dst[p .. p + ext.length] = ext[]; p += ext.length;
    }
    // RSN IE
    if (secured)
    {
        dst[p .. p + wpa2_psk_ccmp_rsn_ie.length] = wpa2_psk_ccmp_rsn_ie[];
        p += wpa2_psk_ccmp_rsn_ie.length;
    }
    return p;
}

// A management frame names its receiver and a network. Either can be everyone.
bool is_for_ap(scope const(ubyte)[] frame, ref const ubyte[6] mac) pure
    => frame.length >= 24 && (frame[4] & 1 || frame[4 .. 10] == mac[]) && (frame[16] & 1 || frame[16 .. 22] == mac[]);

bool matches_ap_probe(scope const(ubyte)[] frame, scope const(char)[] ssid, bool hidden) pure
{
    // A probe request starts its information elements with the SSID.
    if (frame.length < 26 || frame[24] != 0 || frame[25] > frame.length - 26)
        return false;
    immutable size_t length = frame[25];
    return length ? frame[26 .. 26 + length] == cast(const(ubyte)[])ssid : !hidden;
}

unittest
{
    ubyte[128] frame;
    const ubyte[6] mac = [ 0x02, 1, 2, 3, 4, 5 ];
    size_t head = build_beacon_head(frame[], mac, "AP", 6, true);
    assert(frame[0] == 0x80 && frame[34] == 0x31);
    assert(frame[10 .. 16] == mac[] && frame[16 .. 22] == mac[]);
    assert(frame[36 .. 40] == [0, 2, 'A', 'P']);
    assert(frame[head - 3 .. head] == [3, 1, 6]);
    size_t open_tail = build_beacon_tail(frame[head .. $], false);
    size_t secure_tail = build_beacon_tail(frame[head .. $], true);
    assert(secure_tail == open_tail + wpa2_psk_ccmp_rsn_ie.length);
    assert(frame[head + open_tail .. head + secure_tail] == wpa2_psk_ccmp_rsn_ie[]);
    head = build_beacon_head!true(frame[], mac, "AP", 36, true);
    assert(frame[34] == 0x11 && frame[40 .. 43] == [1, 8, 0x8c] && frame[head - 3 .. head] == [3, 1, 36]);
    assert(build_beacon_tail(frame[head .. $], true, 36) == wpa2_psk_ccmp_rsn_ie.length);

    ubyte[28] probe;
    assert(matches_ap_probe(probe[0 .. 26], "AP", false));
    assert(!matches_ap_probe(probe[0 .. 26], "AP", true));
    static immutable ubyte[3] directed = [2, 'A', 'P'];
    probe[25 .. $] = directed[];
    assert(matches_ap_probe(probe[], "AP", true));
    assert(!matches_ap_probe(probe[], "other", true));
    assert(!matches_ap_probe(probe[0 .. 27], "AP", true));

    const ubyte[6] other = [ 0x02, 1, 2, 3, 4, 6 ];
    probe[4 .. 10] = probe[16 .. 22] = 0xff;
    assert(is_for_ap(probe[], mac) && is_for_ap(probe[], other) && !is_for_ap(probe[0 .. 23], mac));
    probe[16 .. 22] = mac[];
    assert(is_for_ap(probe[], mac) && !is_for_ap(probe[], other));
    probe[4 .. 10] = other[];
    assert(!is_for_ap(probe[], mac) && !is_for_ap(probe[], other));
}
