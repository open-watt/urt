module urt.driver.bk7231.wlan_scan;

version (BekenNative):

import urt.driver.wifi : WifiAuth, WifiBand, WifiScanResult;

nothrow @nogc:

// A scan indication owns its payload only until the MAC message is freed.
// Keep the strongest eight distinct BSSIDs, as in the existing scan API.
struct RadioScan
{
nothrow @nogc:
    void clear()
    {
        count = 0;
    }

    size_t copy(WifiScanResult[] output) const
    {
        immutable n = count < output.length ? count : output.length;
        output[0 .. n] = results[0 .. n];
        return count;
    }

    void receive(const(ubyte)[] frame, ushort mhz, byte rssi)
    {
        WifiScanResult ap;
        if (!decode(frame, mhz, ap))
            return;
        ap.rssi = rssi;
        size_t i;
        while (i < count && results[i].bssid != ap.bssid)
            ++i;
        if (i < count)
        {
            if (results[i].rssi >= rssi)
                return;
        }
        else if (count < results.length)
            ++count;
        else if (results[--i].rssi >= rssi)
            return;
        while (i && results[i - 1].rssi < rssi)
        {
            results[i] = results[i - 1];
            --i;
        }
        results[i] = ap;
    }

    private WifiScanResult[8] results;
    private size_t count;
}

// An association selects a single cipher and AKM. This port offers only
// CCMP with PSK, without mandatory management frame protection.
package bool accepts_psk(const(ubyte)[] ies) pure
{
    import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie;

    bool matched;
    while (ies.length)
    {
        if (ies.length < 2 || ies[1] > ies.length - 2)
            return false;
        auto element = ies[0 .. 2 + ies[1]];
        ies = ies[element.length .. $];
        if (element[0] != 48)
            continue;
        if (matched || element.length < 20 || element[2 .. 20] != wpa2_psk_ccmp_rsn_ie[2 .. 20])
            return false;
        if (element.length == 21 || (element.length >= 22 && (element[20] & 0x40)))
            return false;
        if (element.length > 22)
        {
            if (element.length < 24)
                return false;
            immutable end = 24 + 16 * (element[22] | element[23] << 8);
            if (element.length != end && element.length != end + 4)
                return false;
        }
        matched = true;
    }
    return matched;
}

private:

bool decode(const(ubyte)[] frame, ushort mhz, ref WifiScanResult ap)
{
    // Beacon and probe response have the same 24-byte header and 12 fixed bytes.
    if (frame.length < 36 || (frame[0] != 0x80 && frame[0] != 0x50))
        return false;
    ap.bssid[] = frame[16 .. 22];
    ap.band = WifiBand._2_4ghz;
    if (mhz == 2484)
        ap.channel = 14;
    else if (mhz >= 2412 && mhz <= 2472 && (mhz - 2407) % 5 == 0)
        ap.channel = cast(ubyte)((mhz - 2407) / 5);
    bool wpa, rsn, psk, sae, enterprise;
    auto ies = frame[36 .. $];
    while (ies.length)
    {
        if (ies.length < 2 || ies[1] > ies.length - 2)
            return false;
        auto data = ies[2 .. 2 + ies[1]];
        immutable tag = ies[0];
        ies = ies[2 + data.length .. $];
        if (tag == 0)
        {
            if (data.length > ap.ssid_buf.length)
                return false;
            ap.ssid_len = cast(ubyte)data.length;
            ap.ssid_buf[0 .. data.length] = cast(const(char)[])data;
        }
        else if (tag == 3 && data.length == 1)
            ap.channel = data[0];
        else if (tag == 221 && data.length >= 4 && !data[0] && data[1] == 0x50 && data[2] == 0xf2 && data[3] == 1)
            wpa = true;
        else if (tag == 48)
        {
            // Skip RSN version, group suite and pairwise suite list.
            if (data.length < 8 || data[0] != 1 || data[1])
                return false;
            immutable offset = 8 + 4 * (data[6] | data[7] << 8);
            if (offset + 2 > data.length)
                return false;
            immutable n = data[offset] | data[offset + 1] << 8;
            if (!n || offset + 2 + 4 * n > data.length)
                return false;
            rsn = true;
            foreach (i; 0 .. n)
            {
                auto akm = data[offset + 2 + 4 * i .. offset + 6 + 4 * i];
                if (akm[0] || akm[1] != 0x0f || akm[2] != 0xac)
                    continue;
                psk |= akm[3] == 2 || akm[3] == 4 || akm[3] == 6;
                sae |= akm[3] == 8 || akm[3] == 9;
                enterprise |= akm[3] == 1 || akm[3] == 3 || akm[3] == 5;
            }
        }
    }
    if (sae)
        ap.auth = psk ? WifiAuth.wpa2_wpa3_psk : WifiAuth.wpa3_psk;
    else if (enterprise)
        ap.auth = WifiAuth.wpa2_enterprise;
    else if (rsn)
        ap.auth = wpa ? WifiAuth.wpa_wpa2_psk : WifiAuth.wpa2_psk;
    else if (wpa)
        ap.auth = WifiAuth.wpa_psk;
    else if (frame[34] & 0x10)
        ap.auth = WifiAuth.wep;
    return ap.channel >= 1 && ap.channel <= 14;
}

unittest
{
    RadioScan scan;
    ubyte[66] frame;
    frame[0] = 0x80;
    static immutable ubyte[8] prefix = [0, 3, 'a', 0, 'b', 3, 1, 6];
    import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie;

    frame[36 .. 44] = prefix[];
    frame[44 .. 66] = wpa2_psk_ccmp_rsn_ie[];
    assert(accepts_psk(frame[36 .. $]));
    assert(!accepts_psk(frame[36 .. $ - 1]));
    assert(!accepts_psk(frame[36 .. 44]));
    frame[64] = 0x40;
    assert(!accepts_psk(frame[36 .. $]));
    frame[64] = 0;
    frame[63] = 8;
    assert(!accepts_psk(frame[36 .. $]));
    frame[63] = 2;
    WifiScanResult[8] outbuf;
    foreach (i; 0 .. frame.length)
        if (i != 36 && i != 41 && i != 44)
            scan.receive(frame[0 .. i], 2412, -30);
    assert(scan.copy(outbuf[]) == 0);
    foreach (i; 0 .. 10)
    {
        frame[21] = cast(ubyte)i;
        scan.receive(frame[], 2412, cast(byte)(-80 + i));
    }
    assert(scan.copy(outbuf[]) == 8);
    assert(outbuf[0].bssid[5] == 9 && outbuf[7].bssid[5] == 2);
    assert(outbuf[0].ssid == "a\0b" && outbuf[0].channel == 6);
    assert(outbuf[0].auth == WifiAuth.wpa2_psk);
    frame[21] = 4;
    scan.receive(frame[], 2412, -50);
    scan.receive(frame[], 2412, -70);
    assert(scan.copy(outbuf[0 .. 1]) == 8 && outbuf[0].rssi == -50);
    assert(scan.copy(outbuf[]) == 8 && outbuf[1].bssid[5] == 9);
    scan.clear();
    frame[58] = 0xff;
    scan.receive(frame[], 2412, -60);
    assert(!scan.copy(outbuf[]));
}
