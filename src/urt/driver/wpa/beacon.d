module urt.driver.wpa.beacon;

import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie;

nothrow @nogc:


// Beacon head: mgmt header + fixed params + the IEs that precede the
// (kernel-inserted) TIM.
size_t build_beacon_head(ubyte[] dst, const(ubyte)[6] ap_mac, const(char)[] ssid, ubyte channel, bool privacy)
{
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
    immutable bool high_band = channel > 14;
    ushort cap = high_band ? 0x0001 : 0x0001 | 0x0020; // ESS, and ShortPreamble where CCK exists
    if (privacy) cap |= 0x0010;                 // Privacy
    dst[p++] = cap & 0xff; dst[p++] = (cap >> 8) & 0xff;
    // SSID IE
    dst[p++] = 0;
    dst[p++] = cast(ubyte)ssid.length;
    dst[p .. p + ssid.length] = cast(const(ubyte)[])ssid; p += ssid.length;
    p = put_supported(dst, p, high_band);
    // DS parameter set IE (current channel)
    dst[p++] = 3; dst[p++] = 1; dst[p++] = channel;
    return p;
}

// Beacon tail: IEs that follow the TIM. ERP + extended rates + (RSN).
size_t build_beacon_tail(ubyte[] dst, bool secured, bool high_band = false)
{
    size_t p;
    if (!high_band)
        p = put_low_band_elements(dst);
    // RSN IE
    if (secured)
    {
        dst[p .. p + wpa2_psk_ccmp_rsn_ie.length] = wpa2_psk_ccmp_rsn_ie[];
        p += wpa2_psk_ccmp_rsn_ie.length;
    }
    return p;
}

bool matches_ap_probe(scope const(ubyte)[] frame, scope const(char)[] ssid, bool hidden) pure
{
    // A probe request starts its information elements with the SSID.
    if (frame.length < 26 || frame[24] != 0 || frame[25] > frame.length - 26)
        return false;
    immutable size_t length = frame[25];
    return length ? frame[26 .. 26 + length] == cast(const(ubyte)[])ssid : !hidden;
}

package size_t put_rates(ubyte[] dst, size_t p, bool high_band)
{
    p = put_supported(dst, p, high_band);
    return high_band ? p : put_extended(dst, p);
}

private size_t put_low_band_elements(ubyte[] dst)
{
    size_t p;
    // ERP IE
    dst[p++] = 42; dst[p++] = 1; dst[p++] = 0x00;
    return put_extended(dst, p);
}

// Rates in 500 kb/s units with the basic ones flagged. 5 GHz has no DSSS or CCK.
private size_t put_supported(ubyte[] dst, size_t p, bool high_band)
{
    static immutable ubyte[8] mixed = [0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24], ofdm = [0x8c, 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c];
    dst[p++] = 1;
    dst[p++] = 8;
    dst[p .. p + 8] = high_band ? ofdm : mixed;
    return p + 8;
}

private size_t put_extended(ubyte[] dst, size_t p)
{
    static immutable ubyte[4] extended = [0x30, 0x48, 0x60, 0x6c];
    dst[p++] = 50;
    dst[p++] = 4;
    dst[p .. p + 4] = extended;
    return p + 4;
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

    ubyte[28] probe;
    assert(matches_ap_probe(probe[0 .. 26], "AP", false));
    assert(!matches_ap_probe(probe[0 .. 26], "AP", true));
    static immutable ubyte[3] directed = [2, 'A', 'P'];
    probe[25 .. $] = directed[];
    assert(matches_ap_probe(probe[], "AP", true));
    assert(!matches_ap_probe(probe[], "other", true));
    assert(!matches_ap_probe(probe[0 .. 27], "AP", true));
}
