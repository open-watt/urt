/// What the station and the access point share: the requests in wlan_shim.c, their outcomes, and the frames between the
/// vendor's tasks and the main loop.
module urt.driver.bk7258.wlan_link;

version (BK7258Wlan):

import urt.driver.bk7231.pbuf : beken_ethernet_input_handler;
import urt.driver.bk7258.identity : chip_unique_id;
import urt.driver.bk7258.wlan_ap : ap_serves;
version (StockFreeRTOS) import urt.driver.freertos.vendor_tasks : task_sleep;
else import urt.driver.vendor_tasks : task_sleep;
import urt.driver.wifi;
version (StockFreeRTOS) import urt.driver.irq : irq_critical;
import urt.mem : memcpy;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.time : get_time, msecs;

nothrow @nogc:
package:

enum ubyte no_vif = 0xff, all_peers = 0xff;
enum size_t max_frame = 1522;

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

/// The MAC tells its two interfaces apart by the last bits, so both addresses come from one.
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
    => !scanning && operation == Scan.idle;

/// Scans for one network, or for any. One scan runs at a time. The outcome is in `each_network` until the next scan.
bool scan(const(char)[] name, ubyte channel, WifiBand band)
{
    enum ulong scan_ms = 5_000;
    await_scan();
    if (!scan_available())
        return false;
    scanning = true;
    scope(exit) scanning = false;

    // The MAC scans on behalf of a station. Lend it one while there is none.
    ubyte vif = interfaces[WifiVif.sta].vif, lent = no_vif;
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

    operation = Scan.pending;
    if (bk7258_wlan_scan(vif, name.ptr, cast(ubyte)name.length, wanted.ptr, count) != 0)
    {
        operation = Scan.idle;
        return false;
    }
    for (const begun = now_ms(); operation == Scan.pending; task_sleep(5))
    {
        if (now_ms() - begun > scan_ms)
        {
            // The firmware gives us no request ID. Reserve this callback for the old scan.
            operation = Scan.draining;
            return false;
        }
    }
    operation = Scan.idle;
    return true;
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
        version (StockFreeRTOS) auto guard = irq_critical();
        if (used == limit)
            return false;
        append(page);
        return true;
    }

    void append(Page* page)
    {
        version (StockFreeRTOS) auto guard = irq_critical();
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
        version (StockFreeRTOS) auto guard = irq_critical();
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
    version (StockFreeRTOS) uint generation;
    bool up;        // frames pass to and from the network stack
    Frames logins;  // EAPOL, for the interface's own task
}
__gshared Interface[2] interfaces;  // indexed by WifiVif
__gshared Frames management;        // 802.11 frames for the access point's task

void link_changed(WifiVif vif, bool up)
{
    // Frames from before a link change belong to another network.
    version (StockFreeRTOS) auto guard = irq_critical();
    if (interfaces[vif].up != up)
    {
        version (StockFreeRTOS) ++interfaces[vif].generation;
        discard_rx(vif);
    }
    interfaces[vif].up = up;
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
    return bk7258_wlan_send(interfaces[vif].vif, frame.ptr, cast(ushort)(14 + eapol.length)) == 0;
}

bool add_key(WifiVif vif, ubyte peer, ubyte index, const(ubyte)[] key)
    => key.length == 16 && bk7258_wlan_add_key(interfaces[vif].vif, peer, index, key.ptr) == 0;

bool open_interface(WifiVif vif)
{
    await_scan();
    const mac = mac_address(vif);
    ubyte index = no_vif;
    if (bk7258_wlan_add(mac.ptr, vif == WifiVif.ap, &index) != 0)
        return false;
    interfaces[vif].vif = index;
    return true;
}

void close_interface(WifiVif vif)
{
    auto i = &interfaces[vif];
    link_changed(vif, false);
    await_scan();
    if (i.vif != no_vif)
        bk7258_wlan_remove(i.vif);
    i.vif = no_vif;
    i.logins.clear();
}

void set_rx(WifiRxCallback rx, WifiReadyCallback ready)
{
    version (StockFreeRTOS) auto guard = irq_critical();
    if (receiver != rx)
    {
        version (StockFreeRTOS)
            foreach (ref i; interfaces)
                ++i.generation;
        discard_rx(WifiVif.sta);
        discard_rx(WifiVif.ap);
    }
    receiver = rx;
    notify = ready;
    beken_ethernet_input_handler(&receive);
}

bool deliver_rx(ref size_t budget)
{
    while (budget)
    {
        // Detach before the callback, which can close the link.
        auto page = received.pop();
        if (!page)
            break;
        --budget;
        scope(exit) page_free(page);
        auto data = cast(const(ubyte)[])page.data;
        const vif = data[0] ? WifiVif.ap : WifiVif.sta;
        auto frame = data[1 .. $];
        if (vif == WifiVif.ap)
        {
            // The MAC leaves frames between two clients to the host.
            const direct = ap_serves(frame[0 .. 6]);
            if (direct || frame[0] & 1)
                send(vif, frame);
            if (direct)
                continue;
        }
        if (receiver)
            receiver(Wifi(0), vif, frame);
    }
    return received.first !is null;
}

bool send(WifiVif vif, const(ubyte)[] frame)
{
    if (!interfaces[vif].up || frame.length < 14 || frame.length > max_frame ||
        bk7258_wlan_send(interfaces[vif].vif, frame.ptr, cast(ushort)frame.length) != 0)
        return false;
    if (notify)
        notify();
    return true;
}

uint take_drops()
{
    version (StockFreeRTOS) auto guard = irq_critical();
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
enum Scan : ubyte { idle, pending, draining, complete }

__gshared Scan operation;
__gshared bool scanning;
__gshared Frames received;      // each behind one byte that names its interface
__gshared uint drops;
__gshared WifiRxCallback receiver;
__gshared WifiReadyCallback notify;

extern(C) int bk7258_wlan_add(const(ubyte)* mac, bool ap, ubyte* vif);
extern(C) int bk7258_wlan_remove(ubyte vif);
extern(C) int bk7258_wlan_scan(ubyte vif, const(char)* name, ubyte length, const(ubyte)* channels, ubyte count);
extern(C) void bk7258_wlan_networks(void function(void*, const(Network)*) nothrow @nogc found, void* context);
extern(C) int bk7258_wlan_add_key(ubyte vif, ubyte peer, ubyte index, const(ubyte)* key);
extern(C) int bk7258_wlan_send(ubyte vif, const(ubyte)* frame, ushort length);

void await_scan()
{
    while (scanning)
        task_sleep(10);
}

// Runs in a vendor task, whose stack is too small for the network stack.
void receive(uint vif, Page* pages)
{
    WifiVif side;
    if (vif == interfaces[WifiVif.ap].vif)
        side = WifiVif.ap;
    else if (vif != interfaces[WifiVif.sta].vif)
        return free_pages(pages);
    auto i = &interfaces[side];

    version (StockFreeRTOS) const generation = i.generation;
    size_t length;
    for (auto page = pages; page; page = page.next)
        length += page.length;
    const head = cast(const(ubyte)[])pages.data;
    if (length < 14 || length > max_frame || head.length < 14)
        return free_pages(pages);
    const login = head[12] == 0x88 && head[13] == 0x8e;
    if (!login && (!i.up || !receiver))
        return free_pages(pages);

    auto copy = !login && received.used >= max_received ? null : page_alloc(length + !login);
    if (copy)
    {
        auto to = cast(ubyte*)copy.data.ptr;
        if (!login)
            *to++ = side == WifiVif.ap;
        for (auto page = pages; page; page = page.next)
        {
            memcpy(to, page.data.ptr, page.length);
            to += page.length;
        }
    }
    free_pages(pages);
    version (StockFreeRTOS) auto guard = irq_critical();
    version (StockFreeRTOS)
    {
        // Copying may be preempted by a disconnect or receiver replacement.
        if (copy && (i.vif != vif || generation != i.generation))
        {
            page_free(copy);
            return;
        }
    }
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
    version (StockFreeRTOS) auto guard = irq_critical();
    foreach (_; 0 .. received.used)
    {
        auto page = received.pop();
        if ((cast(const(ubyte)[])page.data)[0] == (vif == WifiVif.ap))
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
    if (operation == Scan.pending)
        operation = Scan.complete;
    else if (operation == Scan.draining)
        operation = Scan.idle;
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

void bk7258_wlan_probed(uint peer, uint present)
{
    if (on_probed)
        on_probed(cast(ubyte)peer, present != 0);
}

// A management frame. The vendor's sources name this from their supplicant's side.
int ke_mgmt_packet_tx(const(ubyte)* frame, int length, int vif)
{
    if (vif != interfaces[WifiVif.ap].vif || length < 24 || length > max_frame)
        return 0;
    if (auto page = page_alloc(length))
    {
        memcpy(cast(void*)page.data.ptr, frame, length);
        if (!management.push(page))
            page_free(page);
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

    operation = Scan.draining;
    assert(!scan_available());
    bk7258_wlan_scanned();
    assert(scan_available());
    bk7258_wlan_scanned();
    assert(scan_available());
    operation = Scan.pending;
    bk7258_wlan_scanned();
    assert(operation == Scan.complete);
    operation = Scan.idle;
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
