// How a peer is described to the radio firmware. Both radio generations take the same numbers, in different places.
module urt.driver.qualcomm.peer;

import urt.driver.wifi : WifiBandwidth;
import urt.driver.wifi_radio;

nothrow @nogc:

// What a radio can do, from the firmware's own bits for 802.11n and 802.11ac.
Ability radio_ability(uint ht, uint vht, bool high_band, WifiBandwidth width)
{
    const wide = width >= WifiBandwidth.bw_40mhz;
    Ability found;
    found.wmm = found.ht = true;
    found.vht = high_band;
    found.width = width;
    found.ht_caps = cast(ushort)(ht_no_power_save | (ht & 0x2 ? ht_short_guard_20 : 0) | (ht & 0x8 ? ht_send_stbc : 0) | (ht & 0x30) << 4
        | (ht & 0x40 || (ht & 0x3000) == 0x3000 ? ht_ldpc : 0) | (vht & 3 ? ht_long_amsdu : 0)
        | (wide ? ht_wide | (high_band ? 0 : ht_cck_at_40) | (ht & 0x800 ? ht_short_guard_40 : 0) : 0));
    // 64 KiB bundles, with 8 microseconds between frames.
    found.ampdu = 3 | 6 << 2;
    found.ht_rates[] = 0xff;
    // Beam forming is left out, because nothing here sets it up.
    found.vht_caps = vht & 0x3380_03b3;
    found.vht_receive = found.vht_send = 0xfffa;
    return found;
}

struct PeerDescription
{
nothrow @nogc:

    enum uint streams = 2;

    uint[12] words;         // address, link, whether it is new, id, flags, capability, listen interval, 802.11n abilities, bundle size, spacing, rate flags
    uint stream_count, vht_caps, mode;
    uint[4] vht_rates;      // highest and set, to receive and to send
    uint legacy_count, ht_count;
    ubyte[16] legacy, ht;

    this(uint link, bool high_band, ref const ubyte[6] mac, uint id, uint capability, scope const(ubyte)[] rates, ref const Ability peer, WifiBandwidth width, bool secured)
    {
        words[0] = mac[0] | mac[1] << 8 | mac[2] << 16 | mac[3] << 24;
        words[1] = mac[4] | mac[5] << 8;
        words[2] = link;
        words[3] = 1;
        words[4] = id;
        words[5] = 1 | (peer.wmm ? 2 : 0) | (secured ? 4 : 0);
        words[6] = capability;
        words[7] = 10;
        bool modern;
        foreach (rate; rates)
        {
            if (legacy_count == legacy.length)
                break;
            const cck = rate == 2 || rate == 4 || rate == 11 || rate == 22;
            modern |= !cck;
            legacy[legacy_count++] = cast(ubyte)(rate | (cck ? 0x80 : 0));
        }
        stream_count = 1;
        mode = high_band ? 0 : modern ? 1 : 2;
        if (peer.ht)
            describe(peer, high_band, peer.width < width ? peer.width : width);
    }


private:

    void describe(ref const Ability peer, bool high_band, WifiBandwidth width)
    {
        const wide = width >= WifiBandwidth.bw_40mhz, fast = peer.vht && high_band;
        words[5] |= 0x1000 | (wide ? 0x2000 : 0) | (peer.ht_caps & (ht_send_stbc | ht_receive_stbc) ? 0x8000 : 0) | (peer.ht_caps & ht_ldpc ? 0x1_0000 : 0);
        words[8] = peer.ht_caps;
        words[9] = (1 << 13 + (peer.ampdu & 3)) - 1;
        static immutable ubyte[8] spacing = [0, 1, 1, 1, 2, 4, 8, 16];
        words[10] = spacing[peer.ampdu >> 2 & 7];
        words[11] = 8 | (wide ? 2 : 0) | (peer.ht_caps & (ht_short_guard_20 | ht_short_guard_40) ? 4 : 0) | (peer.ht_caps & ht_send_stbc ? 0x20 : 0)
            | (peer.ht_caps & ht_receive_stbc) >> 8 << 6 | (peer.ht_rates[1] ? 1 : 0);
        foreach (ubyte rate; 0 .. streams * 8)
        {
            if (peer.ht_rates[rate / 8] & 1 << rate % 8)
                ht[ht_count++] = rate;
        }
        // The firmware stops on an empty list, so a client that names no rates gets the compulsory ones.
        if (!ht_count)
        {
            ht_count = 8;
            foreach (ubyte rate; 0 .. 8)
                ht[rate] = rate;
        }
        stream_count = common_streams(peer, fast);
        mode = (wide ? 6 : 4) + (high_band ? 0 : 1);
        if (!fast)
            return;
        const longest = (1 << 13 + (peer.vht_caps >> 23 & 7)) - 1;
        if (longest > words[9])
            words[9] = longest;
        words[5] |= 0x200_0000 | (width == WifiBandwidth.bw_80mhz ? 0x400_0000 : 0);
        vht_caps = peer.vht_caps;
        mode = 8 + width;
        vht_rates[0] = peer.vht_receive_rate;
        vht_rates[1] = peer.vht_receive;
        vht_rates[2] = peer.vht_send_rate;
        vht_rates[3] = peer.vht_send;
    }
}


unittest
{
    static immutable ubyte[6] mac = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55];
    static immutable ubyte[3] rates = [2, 12, 108];
    Ability peer;
    auto p = PeerDescription(3, false, mac, 7, 0x431, rates[], peer, WifiBandwidth.bw_20mhz, true);
    assert(p.words[0] == 0x3322_1102 && p.words[1] == 0x5544 && p.words[2] == 3 && p.words[4] == 7 && p.words[5] == 5);
    assert(p.legacy_count == 3 && p.legacy[0] == 0x82 && p.legacy[1] == 12 && p.mode == 1 && p.stream_count == 1 && !p.ht_count);

    peer.wmm = peer.ht = peer.vht = true;
    peer.width = WifiBandwidth.bw_80mhz;
    peer.ht_rates[0] = 0xff;
    peer.vht_caps = 7 << 23;
    const own = radio_ability(0x3862, 0x3391_79b2, true, WifiBandwidth.bw_80mhz);
    assert(own.vht && own.ht_caps & ht_ldpc && own.ht_caps & ht_short_guard_40 && !(own.ht_caps & ht_cck_at_40) && own.vht_caps == 0x3380_01b2);
    p = PeerDescription(3, true, mac, 7, 0x431, rates[], peer, WifiBandwidth.bw_80mhz, false);
    assert(p.mode == 10 && p.ht_count == 8 && p.words[9] == (1 << 20) - 1 && p.words[5] == 0x600_3003);
}
