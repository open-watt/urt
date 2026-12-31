/// What the station and the access point share: the requests in wlan_shim.c, their outcomes, and the frames between the
/// vendor's tasks and the main loop.
module urt.driver.bk7258.wlan_link;

version (BK7258Wlan):

import urt.driver.bk7231.pbuf : beken_ethernet_input_handler;
import urt.driver.bk7258.identity : chip_unique_id;
import urt.driver.bk7258.wlan_ap : ap_bridging, ap_receive, ap_transmit;
import urt.driver.bk7258.wlan_monitor : await_monitor;
import urt.driver.bk7258.wlan_sta : sta_bridging, sta_ignores, sta_receive, sta_transmit;
import urt.driver.four_address : announcement;
import urt.driver.vendor_tasks : task_sleep;
import urt.driver.wifi;
import urt.mem : memcpy;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.time : get_time, msecs;

nothrow @nogc:
package:

enum ubyte no_vif = 0xff, all_peers = 0xff;
enum size_t max_frame = 1522;
enum ubyte max_aps = 2;

version (BK7239N)
    enum bool has_5ghz = true;
else
    enum bool has_5ghz = false;

WifiBand band_of(ubyte channel)
    => channel > 14 ? WifiBand._5ghz : WifiBand._2_4ghz;

static if (has_5ghz)
    static immutable ubyte[26] channels = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13,
        36, 40, 44, 48, 52, 56, 60, 64, 149, 153, 157, 161, 165];
else
    static immutable ubyte[13] channels = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13];

/// Channel 0 leaves the choice open.
bool channel_usable(ubyte channel, WifiBand band)
{
    if (band != WifiBand.any && band != WifiBand._2_4ghz && !(has_5ghz && band == WifiBand._5ghz))
        return false;
    if (!channel)
        return true;
    if (band != WifiBand.any && band != band_of(channel))
        return false;
    foreach (known; channels)
        if (known == channel)
            return true;
    return false;
}

/// An access point must keep off the channels it would share with radar.
bool channel_hosts(ubyte channel)
    => channel && channel_usable(channel, WifiBand.any) && (channel <= 48 || channel >= 149);

ubyte ap_operating_channel(ubyte requested, ubyte station)
{
    const selected = station ? station : requested;
    return channel_hosts(selected) ? selected : 0;
}

/// The strings are lent for the duration of a callback.
struct Network
{
nothrow @nogc:
    const(ubyte)* address, element_data;
    ushort length, capabilities;
    short rssi;
    ubyte channel;

    const(ubyte)[] elements() const
        => element_data[0 .. length];

    const(char)[] name() const
    {
        auto e = element(elements, 0);
        return e.length <= 32 ? cast(const(char)[])e : null;
    }
}

/// The body of the first element of a kind, or null.
const(ubyte)[] element(const(ubyte)[] list, ubyte id)
{
    for (; list.length >= 2 && list.length >= 2 + list[1]; list = list[2 + list[1] .. $])
        if (list[0] == id)
            return list[2 .. 2 + list[1]];
    return null;
}

/// The rates of a client that the band has, as the client lists them. 5 GHz lacks 1, 2, 5.5 and 11 Mbit/s.
ubyte shared_rates(const(ubyte)[] elements, ubyte channel, ref ubyte[12] rates)
{
    static immutable ubyte[12] known = [2, 4, 11, 22, 12, 18, 24, 36, 48, 72, 96, 108];
    ubyte used;
    static immutable ubyte[2] lists = [1, 50];
    foreach (id; lists)
        foreach (rate; element(elements, id))
            foreach (k; known[band_of(channel) == WifiBand._5ghz ? 4 : 0 .. $])
                if (k == (rate & 0x7f) && used < rates.length)
                    rates[used++] = rate;
    return used;
}

/// How a network admits its stations, from its beacon.
WifiAuth network_auth(ushort capabilities, const(ubyte)[] elements)
{
    enum ushort privacy = 0x10;
    static immutable ubyte[4] wpa = [0, 0x50, 0xf2, 1];

    bool psk, sae, enterprise;
    const rsn = element(elements, 0x30);
    if (rsn.length >= 8)
    {
        // Version and group cipher, then the counted lists of pairwise ciphers and logins.
        size_t at = 6;
        const ciphers = rsn[at] | rsn[at + 1] << 8;
        at += 2 + ciphers * 4;
        const logins = at + 2 <= rsn.length ? rsn[at] | rsn[at + 1] << 8 : 0;
        at += 2;
        foreach (i; 0 .. logins)
        {
            if (at + 4 > rsn.length)
                break;
            const kind = rsn[at + 3];
            psk |= kind == 2 || kind == 4 || kind == 6;
            sae |= kind == 8 || kind == 24;
            enterprise |= kind == 1 || kind == 3 || kind == 5;
            at += 4;
        }
    }
    bool old;
    for (auto rest = elements; rest.length >= 2 && rest.length >= 2 + rest[1]; rest = rest[2 + rest[1] .. $])
        old |= rest[0] == 0xdd && rest[1] >= 4 && rest[2 .. 6] == wpa;

    if (sae)
        return psk ? WifiAuth.wpa2_wpa3_psk : WifiAuth.wpa3_psk;
    if (psk)
        return old ? WifiAuth.wpa_wpa2_psk : WifiAuth.wpa2_psk;
    if (enterprise)
        return WifiAuth.wpa2_enterprise;
    if (old)
        return WifiAuth.wpa_psk;
    return capabilities & privacy ? WifiAuth.wep : WifiAuth.open;
}

ulong now_ms()
    => get_time().ticks / msecs(1).ticks;

void wipe(T)(ref T secret)
{
    import core.volatile : volatileStore;
    foreach (ref c; cast(ubyte[])secret[])
        volatileStore(&c, 0);
}

/// The MAC tells its two interfaces apart by the last bit, so both addresses come from one. A second access point has the
/// station's, because the two never run together.
ubyte[6] mac_address(WifiVif vif)
{
    // No address is assigned to these chips. Fold the device number into a locally administered one.
    ulong id = chip_unique_id();
    ulong hash = 0xcbf2_9ce4_8422_2325;
    foreach (i; 0 .. 8)
        hash = (hash ^ (id >> i * 8 & 0xff)) * 0x100_0000_01b3;
    ubyte[6] mac;
    foreach (i, ref b; mac)
        b = cast(ubyte)(hash >> i * 8);
    mac[0] = mac[0] & 0xfc | 2;
    mac[5] = cast(ubyte)(mac[5] & 0xfc | (vif == WifiVif.ap));
    return mac;
}

bool scan_available()
    => !scanning;

/// Scans for one network, or for any. One scan runs at a time. The outcome is in `each_network` until the next scan.
bool scan(const(char)[] name, ubyte channel, WifiBand band)
{
    enum ulong scan_ms = 8_000, cancel_ms = 6_000, stray_ms = 1_000;
    await_scan();
    scanning = true;
    await_monitor();
    scope(exit) scanning = false;

    // The MAC scans on behalf of a station. Lend it one while there is none. It has room for two interfaces, so a second
    // access point has to do instead.
    ubyte vif = interfaces[WifiVif.sta].vif, lent = no_vif;
    if (vif == no_vif)
        vif = interfaces[WifiVif.ap + 1].vif;
    if (vif == no_vif)
    {
        const mac = mac_address(WifiVif.sta);
        if (bk7258_wlan_add(mac.ptr, false, &lent) != 0)
            return false;
        vif = lent;
    }
    scope(exit) if (lent != no_vif)
        bk7258_wlan_remove(lent);

    ubyte[channels.length] wanted;
    ubyte count;
    foreach (c; channels)
        if ((!channel || c == channel) && channel_usable(c, band))
            wanted[count++] = c;

    scan_ended = false;
    if (bk7258_wlan_scan(vif, name.ptr, cast(ubyte)name.length, wanted.ptr, count) != 0)
        return false;
    if (scan_ends_within(scan_ms))
        return true;
    // Its end carries no request ID, so nothing else may start until it has come. The MAC ends every scan within 10 s,
    // even if the cancel does not reach it.
    if (bk7258_wlan_cancel_scan())
        scan_ends_within(stray_ms);
    else if (!scan_ends_within(cancel_ms))
        assert(false, "the radio lost a scan");
    return false;
}

void each_network(scope void delegate(ref const Network) nothrow @nogc found)
{
    extern(C) static void pass(void* context, const(Network)* network)
    {
        (*cast(typeof(found)*)context)(*network);
    }
    bk7258_wlan_networks(&pass, &found);
}

/// Frames waiting for a task. A full queue drops, and the peer sends again.
struct Frames
{
nothrow @nogc:
    enum uint limit = 8;
    Page* first, last;
    uint used;

    bool push(Page* page)
    {
        if (used == limit)
            return false;
        append(page);
        return true;
    }

    void append(Page* page)
    {
        page.next = null;
        if (last)
            last.next = page;
        else
            first = page;
        last = page;
        ++used;
    }

    Page* pop()
    {
        auto page = first;
        if (page)
        {
            first = page.next;
            if (!first)
                last = null;
            page.next = null;
            --used;
        }
        return page;
    }

    void clear()
    {
        while (auto page = pop())
            page_free(page);
    }
}

/// One side of the radio, as the frame paths see it.
struct Interface
{
    ubyte vif = no_vif;
    bool up;        // frames pass to and from the network stack
    bool addressed; // the network stack has sent from an address of its own
    Frames logins;      // EAPOL, for the interface's own task
    Frames management;  // 802.11 frames for an access point's task
}
__gshared Interface[WifiVif.ap + max_aps] interfaces;   // indexed by WifiVif

void link_changed(WifiVif vif, bool up)
{
    // Frames from before a link change belong to another network.
    if (interfaces[vif].up != up)
        discard_rx(vif);
    interfaces[vif].up = up;
    interfaces[vif].addressed = false;
}

/// Sends a login frame, which needs no link yet.
bool send_login(WifiVif vif, const(ubyte)[6] peer, const(ubyte)[] eapol)
{
    ubyte[14 + 256] frame = void;
    if (interfaces[vif].vif == no_vif || eapol.length > frame.length - 14)
        return false;
    frame[0 .. 6] = peer[];
    frame[6 .. 12] = mac_address(vif)[];
    frame[12] = 0x88;
    frame[13] = 0x8e;
    frame[14 .. 14 + eapol.length] = eapol[];
    return bk7258_wlan_send(interfaces[vif].vif, all_peers, frame.ptr, cast(ushort)(14 + eapol.length)) == 0;
}

bool add_key(WifiVif vif, ubyte peer, ubyte index, const(ubyte)[] key)
    => key.length == 16 && bk7258_wlan_add_key(interfaces[vif].vif, peer, index, key.ptr) == 0;

/// Yields, and gives up once the request is withdrawn. Needs close_interface afterwards, even if it fails.
bool open_interface(WifiVif vif, scope bool delegate() nothrow @nogc wanted)
{
    // The station and the second access point share an address. The other one may still be opening or closing.
    if (vif != WifiVif.ap)
    {
        while (shared_by != no_vif && shared_by != vif)
        {
            task_sleep(2);
            if (!wanted())
                return false;
        }
        shared_by = vif;
    }
    await_scan();
    changing = true;
    scope(exit) changing = false;
    await_monitor();
    if (!wanted())
        return false;
    const mac = mac_address(vif);
    ubyte index = no_vif;
    if (bk7258_wlan_add(mac.ptr, vif != WifiVif.sta, &index) != 0)
        return false;
    interfaces[vif].vif = index;
    return true;
}

void close_interface(WifiVif vif)
{
    auto i = &interfaces[vif];
    link_changed(vif, false);
    await_scan();
    changing = true;
    if (i.vif != no_vif)
        bk7258_wlan_remove(i.vif);
    i.vif = no_vif;
    changing = false;
    if (shared_by == vif)
        shared_by = no_vif;
    i.logins.clear();
    i.management.clear();
}

void set_rx(WifiRxCallback rx, WifiReadyCallback ready)
{
    if (receiver != rx)
    {
        foreach (i; 0 .. interfaces.length)
            discard_rx(cast(WifiVif)i);
    }
    receiver = rx;
    notify = ready;
    beken_ethernet_input_handler(&receive);
}

bool deliver_rx(ref size_t budget)
{
    while (received.first && budget)
    {
        --budget;
        // Detach before the callback, which can close the link.
        auto page = received.pop();
        scope(exit) page_free(page);
        auto data = cast(const(ubyte)[])page.data;
        const vif = cast(WifiVif)data[0];
        auto frame = data[3 .. $];
        if (!(vif == WifiVif.sta ? sta_receive(frame, data[2] != 0) : ap_receive(vif, data[1], frame)))
            continue;
        if (receiver)
            receiver(Wifi(0), vif, frame);
    }
    return received.first !is null;
}

bool send(WifiVif vif, const(ubyte)[] frame)
{
    if (frame.length < 14 || frame.length > max_frame || !(vif == WifiVif.sta ? sta_transmit(frame) : ap_transmit(vif, frame)))
        return false;
    interfaces[vif].addressed |= names_sender(frame);
    if (notify)
        notify();
    return true;
}

/// A peer gets the frame with four addresses.
bool transmit(WifiVif vif, const(ubyte)[] frame, ubyte peer = all_peers)
    => interfaces[vif].up && bk7258_wlan_send(interfaces[vif].vif, peer, frame.ptr, cast(ushort)frame.length) == 0;

void announce(WifiVif vif, ubyte peer, ref const ubyte[6] to, bool reply)
{
    const from = mac_address(vif);
    const frame = announcement(to, from, reply);
    transmit(vif, frame[], peer);
}

uint take_drops()
{
    const n = drops;
    drops = 0;
    return n;
}

alias JoinOutcome = void function(uint status, const(ubyte)[6] bssid, ubyte peer) nothrow @nogc;
__gshared JoinOutcome on_joined;
__gshared void function(uint reason) nothrow @nogc on_left;
__gshared void function(ubyte peer, bool present) nothrow @nogc on_probed;

extern(C) int bk7258_wlan_init();
extern(C) int bk7258_wlan_join(ubyte vif, const(char)* name, ubyte length, const(ubyte)* bssid, ubyte channel,
    const(ubyte)* element, ubyte element_length);
extern(C) int bk7258_wlan_leave(ubyte vif, ushort reason);
extern(C) int bk7258_wlan_authorize(ubyte peer);
extern(C) int bk7258_wlan_rssi(ubyte peer);
extern(C) uint bk7258_wlan_idle(ubyte peer);
extern(C) int bk7258_wlan_start_ap(ubyte vif, ubyte channel, const(ubyte)* beacon, ushort length, ushort map, bool secured);
extern(C) int bk7258_wlan_stop_ap(ubyte vif);
extern(C) int bk7258_wlan_add_client(ubyte vif, const(ubyte)* mac, ushort aid, const(ubyte)* rates, ubyte count, ubyte* peer);
extern(C) int bk7258_wlan_remove_client(ubyte peer);
extern(C) int bk7258_wlan_probe_client(ubyte vif, ubyte peer);
extern(C) int bk7258_wlan_send_management(ubyte vif, const(ubyte)* frame, ushort length);


private:

enum uint max_received = 24;
__gshared bool scanning, scan_ended;
__gshared bool changing;                // an interface is coming or going, so a scan must not borrow one
__gshared ubyte shared_by = no_vif;     // the WifiVif that has the address of the station and the second access point
__gshared Frames received;      // each behind three bytes: its interface, its sender, and whether it had four addresses
__gshared uint drops;
__gshared WifiRxCallback receiver;
__gshared WifiReadyCallback notify;

extern(C) int bk7258_wlan_add(const(ubyte)* mac, bool ap, ubyte* vif);
extern(C) int bk7258_wlan_remove(ubyte vif);
extern(C) int bk7258_wlan_scan(ubyte vif, const(char)* name, ubyte length, const(ubyte)* channels, ubyte count);
extern(C) bool bk7258_wlan_cancel_scan();
extern(C) void bk7258_wlan_networks(void function(void*, const(Network)*) nothrow @nogc found, void* context);
extern(C) int bk7258_wlan_add_key(ubyte vif, ubyte peer, ubyte index, const(ubyte)* key);
extern(C) ubyte bk7258_wlan_sender();
extern(C) bool bk7258_wlan_four_address();
extern(C) int bk7258_wlan_send(ubyte vif, ubyte peer, const(ubyte)* frame, ushort length);

void await_scan()
{
    while (scanning || changing)
        task_sleep(10);
}

/// Whether a frame comes from an address that DHCP or the user has assigned. DHCP itself asks from 0.0.0.0.
bool names_sender(const(ubyte)[] frame)
{
    const type = frame[12] << 8 | frame[13];
    if (type == 0x0806 && frame.length >= 32)
        return frame[28 .. 32] != (ubyte[4]).init;
    if (type == 0x0800 && frame.length >= 30)
        return frame[26 .. 30] != (ubyte[4]).init;
    enum ubyte link_local = 0xfe;
    return type == 0x86dd && frame.length >= 38 && frame[22] && frame[22] != link_local;
}

bool scan_ends_within(ulong ms)
{
    for (const begun = now_ms(); !scan_ended; task_sleep(5))
        if (now_ms() - begun > ms)
            return false;
    return true;
}

// Runs in a vendor task, whose stack is too small for the network stack.
void receive(uint vif, Page* pages)
{
    ubyte side = 0;
    while (side < interfaces.length && interfaces[side].vif != vif)
        ++side;
    if (vif == no_vif || side == interfaces.length)
        return free_pages(pages);
    auto i = &interfaces[side];

    size_t length;
    for (auto page = pages; page; page = page.next)
        length += page.length;
    const head = cast(const(ubyte)[])pages.data;
    if (length < 14 || length > max_frame || head.length < 14)
        return free_pages(pages);
    const login = head[12] == 0x88 && head[13] == 0x8e;
    if (!login && (!i.up || !receiver))
        return free_pages(pages);

    auto copy = !login && received.used >= max_received ? null : page_alloc(login ? length : length + 3);
    if (copy)
    {
        auto to = cast(ubyte*)copy.data.ptr;
        if (!login)
        {
            *to++ = side;
            *to++ = bk7258_wlan_sender();
            *to++ = bk7258_wlan_four_address();
        }
        for (auto page = pages; page; page = page.next)
        {
            memcpy(to, page.data.ptr, page.length);
            to += page.length;
        }
    }
    free_pages(pages);
    if (!copy)
        ++drops;
    else if (!login)
    {
        received.append(copy);
        if (received.used == 1 && notify)
            notify();
    }
    else if (!i.logins.push(copy))
        page_free(copy);
}

void discard_rx(WifiVif vif)
{
    foreach (_; 0 .. received.used)
    {
        auto page = received.pop();
        if ((cast(const(ubyte)[])page.data)[0] == vif)
            page_free(page);
        else
            received.append(page);
    }
}

void free_pages(Page* pages)
{
    while (pages)
    {
        auto next = pages.next;
        pages.next = null;
        page_free(pages);
        pages = next;
    }
}


extern(C):

void bk7258_wlan_scanned()
{
    scan_ended = true;
}

void bk7258_wlan_joined(uint status, const(ubyte)* bssid, uint peer)
{
    if (on_joined)
        on_joined(status, bssid[0 .. 6], cast(ubyte)peer);
}

void bk7258_wlan_left(uint reason)
{
    if (on_left)
        on_left(reason);
}

void urt_four_address_heard(ubyte peer, bool encrypted)
{
    if (!sta_bridging(peer, encrypted))
        ap_bridging(peer, encrypted);
}

bool urt_ignores_broadcast(ubyte peer, const(ubyte)* source)
    => sta_ignores(peer, source[0 .. 6]);

void bk7258_wlan_probed(uint peer, uint present)
{
    if (on_probed)
        on_probed(cast(ubyte)peer, present != 0);
}

// A management frame. The vendor's sources name this from their supplicant's side.
int ke_mgmt_packet_tx(const(ubyte)* frame, int length, int vif)
{
    if (length < 24 || length > max_frame)
        return 0;
    // The interface is the one the MAC last knew the sender on, and a broadcast comes once.
    const receiver = frame[4 .. 10];
    foreach (side; WifiVif.ap .. interfaces.length)
    {
        auto i = &interfaces[side];
        if (i.vif == no_vif || (!(receiver[0] & 1) && receiver != mac_address(cast(WifiVif)side)[]))
            continue;
        if (auto page = page_alloc(length))
        {
            memcpy(cast(void*)page.data.ptr, frame, length);
            if (!i.management.push(page))
                page_free(page);
        }
    }
    return 0;
}

unittest
{
    assert(ap_operating_channel(1, 0) == 1 && ap_operating_channel(1, 6) == 6);
    assert(ap_operating_channel(36, 0) == (has_5ghz ? 36 : 0));
    assert(ap_operating_channel(36, 149) == (has_5ghz ? 149 : 0));
    foreach (ubyte c; 52 .. 65)
        assert(!ap_operating_channel(c, 0) && !ap_operating_channel(36, c));
}

unittest
{
    ubyte[42] frame;
    assert(!names_sender(frame[0 .. 14]));
    frame[12] = 8;
    assert(!names_sender(frame[]));     // DHCP discover
    frame[26] = 192;
    assert(names_sender(frame[]) && !names_sender(frame[0 .. 29]));
    frame[13] = 6;
    assert(!names_sender(frame[]));     // ARP probe
    frame[28] = 192;
    assert(names_sender(frame[]));
    frame[12] = 0x86;
    frame[13] = 0xdd;
    frame[22] = 0;
    assert(!names_sender(frame[]));
    frame[22] = 0xfe;
    assert(!names_sender(frame[]));
    frame[22] = 0x20;
    assert(names_sender(frame[]));
}

unittest
{
    static immutable ubyte[26] wpa2 = [0, 2, 'a', 'b', 0x30, 20, 1, 0, 0, 15, 172, 4, 1, 0, 0, 15, 172, 4, 1, 0, 0, 15, 172, 2, 0, 0];
    static immutable ubyte[30] both = [0, 2, 'a', 'b', 0x30, 24, 1, 0, 0, 15, 172, 4, 1, 0, 0, 15, 172, 4, 2, 0, 0, 15, 172, 2,
        0, 15, 172, 8, 0, 0];
    assert(element(wpa2[], 0) == cast(const(ubyte)[])"ab" && element(wpa2[], 3) is null);
    assert(element(wpa2[0 .. 20], 0x30) is null);

    static immutable ubyte[15] listed = [0, 1, 'a', 1, 6, 0x82, 0x84, 0x8c, 0x12, 0xff, 5, 50, 2, 0x6c, 0x60];
    ubyte[12] rates;
    assert(shared_rates(listed[], 6, rates) == 6 && rates[0 .. 6] == [0x82, 0x84, 0x8c, 0x12, 0x6c, 0x60]);
    assert(shared_rates(listed[], 36, rates) == 4 && rates[0 .. 4] == [0x8c, 0x12, 0x6c, 0x60]);
    assert(!shared_rates(listed[0 .. 3], 6, rates));
    assert(network_auth(0x11, wpa2[]) == WifiAuth.wpa2_psk);
    assert(network_auth(0x11, both[]) == WifiAuth.wpa2_wpa3_psk);
    assert(network_auth(0x11, wpa2[0 .. 4]) == WifiAuth.wep && network_auth(1, null) == WifiAuth.open);
    // A list that claims more than the element holds.
    static immutable ubyte[12] short_list = [0x30, 10, 1, 0, 0, 15, 172, 4, 9, 0, 0, 15];
    assert(network_auth(0x11, short_list[]) == WifiAuth.wep);

    const sta = mac_address(WifiVif.sta), ap = mac_address(WifiVif.ap);
    assert(sta[0 .. 5] == ap[0 .. 5] && sta[5] + 1 == ap[5] && (sta[0] & 3) == 2);
}
