/// Ethernet handoff for wlan0 (station) and wlan1 (access point) between cooperative Realtek tasks and the main loop.
module urt.driver.ameba.wlan_packets;

version (AmebaD)
{
    version (AmebaWlan)
        version = StationPackets;
}
else version (unittest)
    version = StationPackets;

version (StationPackets):

import urt.driver.ameba.wlan_glue : wlan_receive_handler;
import urt.driver.wifi : Wifi, WifiVif, WifiRxCallback, WifiReadyCallback;
import urt.mem.alloc : alloc, free;

nothrow @nogc:


/// Register from the main loop. The ready callback may only schedule service.
void set_rx(WifiRxCallback rx, WifiReadyCallback ready)
{
    if (receiver != rx)
        discard_pending();
    receiver = rx;
    notify = ready;
    wlan_receive_handler = rx ? &receive : null;
    if (count && notify)
        notify();
}

/// Called from the SDK event path before forwarding a link notification.
package void link_changed(int index, bool up)
{
    // Frames from before a link change belong to another peer or network.
    foreach (i; 0 .. count)
    {
        auto p = &pending[(head + i) % pending.length];
        if (p.index == index && p.data.ptr)
        {
            free(p.data);
            p.data = null;
        }
    }
    connected[index] = up;
}

package bool deliver_rx(size_t budget)
{
    while (count && budget)
    {
        --budget;
        // Detach before dispatch. The callback can unregister or drop the link.
        auto frame = pop();
        if (!frame.data.ptr)
            continue;
        scope(exit) free(frame.data);
        receiver(Wifi(0), frame.index ? WifiVif.ap : WifiVif.sta, frame.data);
    }
    return count != 0;
}

/// Borrow the caller's frame for this call only. True means the SDK took
/// the copy, including when it subsequently drops it. No air ACK is available.
bool wlan_tx(int index, const(ubyte)[] frame)
{
    return connected[index] && wlan_send(index, frame);
}

/// As `wlan_tx`, but also before the link is up, for login frames.
package bool wlan_send(int index, const(ubyte)[] frame)
{
    if (!valid_length(frame.length))
        return false;

    // Match the SDK's rltk_wlan_send exclusion against interface shutdown.
    {
        save_and_cli();
        scope(exit) restore_flags();
        if (!rltk_wlan_check_isup(index))
            return false;
        rltk_wlan_tx_inc(index);
    }
    scope(exit)
    {
        save_and_cli();
        rltk_wlan_tx_dec(index);
        restore_flags();
    }

    const size = cast(uint)frame.length;
    auto skb = rltk_wlan_alloc_skb(size);
    if (!skb)
        return false;
    if (!skb.tail || skb.end < skb.tail || skb.end - skb.tail < size)
    {
        kfree_skb(skb);
        return false;
    }
    skb_put(skb, size)[0 .. size] = frame;
    rltk_wlan_send_skb(index, skb);
    return true;
}

private:

// The SDK lends the skb only until netif_rx returns. Keep at most six
// Ethernet frames, with no payload storage reserved while idle.
struct Pending
{
    ubyte[] data;
    int index;
}
__gshared Pending[6] pending;
__gshared size_t head, count;
__gshared uint rx_drops;

package uint take_drops()
{
    const drops = rx_drops;
    rx_drops = 0;
    return drops;
}
__gshared bool[2] connected;
__gshared WifiRxCallback receiver;
__gshared WifiReadyCallback notify;

bool valid_length(size_t length)
    => length >= 14 && length <= 1522;

void receive(int netif, uint length)
{
    if (netif < 0 || netif > 1 || !connected[netif] || !valid_length(length))
        return;
    if (count == pending.length)
    {
        ++rx_drops;
        return;
    }
    auto skb = rltk_wlan_get_recv_skb(netif);
    if (!skb || !skb.data || skb.len != length || skb.end < skb.data || skb.end - skb.data < length)
        return;
    auto copy = cast(ubyte[])alloc(length, 4);
    if (!copy.ptr)
    {
        ++rx_drops;
        return;
    }
    copy[] = skb.data[0 .. length];
    pending[(head + count) % pending.length] = Pending(copy, netif);
    if (++count == 1 && notify)
        notify();
}

Pending pop()
{
    auto frame = pending[head];
    pending[head] = Pending.init;
    head = (head + 1) % pending.length;
    --count;
    return frame;
}

void discard_pending()
{
    while (count)
    {
        auto frame = pop();
        if (frame.data.ptr)
            free(frame.data);
    }
}

// Prefix of the pinned SDK's sk_buff (skbuff.h).
struct Skb
{
    void* next, prev, list;
    ubyte* head, data, tail, end;
    void* dev;
    uint len;
}

version (AmebaD)
{
    import urt.driver.ameba.osdep : save_and_cli, restore_flags;

    static assert(Skb.data.offsetof == 16 && Skb.tail.offsetof == 20 &&
                  Skb.end.offsetof == 24 && Skb.len.offsetof == 32);

    extern(C) Skb* rltk_wlan_get_recv_skb(int index);
    extern(C) ubyte rltk_wlan_check_isup(int index);
    extern(C) void rltk_wlan_tx_inc(int index);
    extern(C) void rltk_wlan_tx_dec(int index);
    extern(C) Skb* rltk_wlan_alloc_skb(uint length);
    extern(C) ubyte* skb_put(Skb* skb, uint length);
    extern(C) void kfree_skb(Skb* skb);
    extern(C) void rltk_wlan_send_skb(int index, Skb* skb);
}
else version (unittest)
{
    import urt.driver.ameba.wlan_glue : netif_rx;

    __gshared Skb incoming, outgoing;
    __gshared ubyte[1522] borrowed, storage;
    __gshared bool masked, up, exhausted, short_buffer, owned, reconnect;
    __gshared uint refs, sends, releases, wakes, delivered;
    __gshared ubyte expected;

    void save_and_cli()
    {
        assert(!masked);
        masked = true;
    }

    void restore_flags()
    {
        assert(masked);
        masked = false;
    }

    ubyte rltk_wlan_check_isup(int index)
    {
        assert(masked);
        return up;
    }

    void rltk_wlan_tx_inc(int index)
    {
        assert(masked && !refs);
        ++refs;
    }

    void rltk_wlan_tx_dec(int index)
    {
        assert(masked && refs == 1 && !owned);
        --refs;
    }

    Skb* rltk_wlan_alloc_skb(uint length)
    {
        assert(refs && !masked && !owned && length <= storage.length);
        if (exhausted)
            return null;
        owned = true;
        outgoing.data = outgoing.tail = storage.ptr;
        outgoing.end = storage.ptr + length - (short_buffer ? 1 : 0);
        outgoing.len = 0;
        return &outgoing;
    }

    ubyte* skb_put(Skb* skb, uint length)
    {
        assert(owned && skb.tail + length <= skb.end);
        auto old = skb.tail;
        skb.tail += length;
        skb.len += length;
        return old;
    }

    void kfree_skb(Skb* skb)
    {
        assert(owned && !skb.len);
        owned = false;
        ++releases;
    }

    void rltk_wlan_send_skb(int index, Skb* skb)
    {
        assert(owned && !masked && refs && skb.tail == skb.data + skb.len);
        owned = false;
        ++sends;
    }

    Skb* rltk_wlan_get_recv_skb(int index)
        => &incoming;

    void inject(int index, ubyte value)
    {
        borrowed[] = value;
        incoming.data = borrowed.ptr;
        incoming.end = borrowed.ptr + borrowed.length;
        incoming.len = borrowed.length;
        netif_rx(index, incoming.len);
        borrowed[] = 0xff; // the driver takes its buffer back
    }

    void consume(Wifi wifi, WifiVif vif, const(ubyte)[] data)
    {
        assert(data.length == borrowed.length && vif == (expected & 0x80 ? WifiVif.ap : WifiVif.sta));
        foreach (value; data)
            assert(value == expected);
        ++expected;
        ++delivered;
        if (reconnect)
        {
            link_changed(0, false);
            link_changed(0, true);
        }
    }

    unittest
    {
        take_drops();
        set_rx(&consume, () { ++wakes; });
        inject(0, 7);
        assert(!count && !wlan_tx(0, borrowed));

        link_changed(0, true);
        assert(!wlan_tx(0, borrowed) && !refs && !masked);
        up = true;
        assert(!wlan_tx(0, borrowed[0 .. 13]) && !wlan_tx(1, borrowed));
        exhausted = true;
        assert(!wlan_tx(0, borrowed) && !refs && !sends);
        exhausted = false;
        short_buffer = true;
        assert(!wlan_tx(0, borrowed) && !refs && !sends && releases == 1);
        short_buffer = false;
        borrowed[] = 23;
        assert(wlan_tx(0, borrowed) && !refs && sends == 1 && storage == borrowed);

        netif_rx(0, 13);
        netif_rx(0, 1523);
        netif_rx(2, 14);
        assert(!count && !wakes);
        foreach (i; 0 .. pending.length + 1)
            inject(0, cast(ubyte)(1 + i));
        assert(count == pending.length && wakes == 1 && !delivered && take_drops() == 1 && !take_drops());
        expected = 1;
        assert(deliver_rx(2) && delivered == 2);
        assert(!deliver_rx(8) && delivered == pending.length);

        link_changed(1, true);
        inject(0, 1);
        inject(1, 0x81);
        link_changed(0, false);
        expected = 0x81;
        delivered = 0;
        assert(!deliver_rx(8) && delivered == 1);
        link_changed(0, true);
        inject(0, 1);
        inject(0, 2);
        expected = 1;
        reconnect = true;
        assert(!deliver_rx(8) && delivered == 2);
        reconnect = false;

        inject(1, 0x81);
        set_rx(null, null);
        assert(!count && !deliver_rx(8) && delivered == 2);
        link_changed(0, false);
        link_changed(1, false);
        up = false;
    }
}
