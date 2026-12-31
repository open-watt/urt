module urt.driver.four_address;

import urt.hash : fnv1a;

nothrow @nogc:

/// Where an access point's frame goes.
struct Route
{
    uint bridges;   // send a four-address copy to each of these clients
    bool air;       // send as an ordinary frame
    bool host;      // pass to the access point's own interface
}

/// A station sends this with four addresses to say that it bridges. An access point that repeats every broadcast with four
/// addresses sends its reply the same way. The Ethernet type is for local experiments, so others may use it too.
ubyte[60] announcement(ref const ubyte[6] to, ref const ubyte[6] from, bool reply) pure
{
    ubyte[60] frame = 0;
    frame[0 .. 6] = to[];
    frame[6 .. 12] = from[];
    frame[12 .. 20] = announcement_tag;
    frame[20] = announcement_kind(reply);
    return frame;
}

bool is_announcement(const(ubyte)[] frame, bool reply) pure
    => frame.length > 20 && frame[12 .. 20] == announcement_tag && frame[20] == announcement_kind(reply);

/// An ordinary Wi-Fi frame can only come from the client that sent it. A client that bridges other devices sends
/// four-address frames, so its access point has to learn which client each device is behind.
struct FourAddress(ubyte max_clients)
{
nothrow @nogc:
    static assert(max_clients <= 32);

    enum ubyte host = 0xff;

    bool active() const pure
        => _bridges != 0;

    bool bridges(ubyte client) const pure
        => client < max_clients && (_bridges & 1u << client) != 0;

    const(ubyte)[6]* address(ubyte client) const pure return
        => client < max_clients && _clients[client].joined ? &_clients[client].mac : null;

    ubyte access_point(ubyte client) const pure
        => address(client) ? _clients[client].ap : host;

    void join(ubyte client, ubyte ap, ref const ubyte[6] mac)
    {
        leave(client);
        if (client >= max_clients)
            return;
        if (auto d = find(ap, mac))
            *d = Device.init;
        _clients[client] = Client(mac, ap, true);
    }

    void bridging(ubyte client)
    {
        if (address(client))
            _bridges |= 1u << client;
    }

    void leave(ubyte client)
    {
        if (client >= max_clients)
            return;
        _clients[client] = Client.init;
        _bridges &= ~(1u << client);
        // Nothing is learned without a bridge, so what the host's devices do would go unnoticed.
        foreach (ref d; _devices)
            if (d.used && (d.via == client || !_bridges))
                d = Device.init;
    }

    /// An access point has closed. The next one may have other devices behind its host.
    void close(ubyte ap)
    {
        foreach (ubyte i, ref c; _clients)
            if (c.joined && c.ap == ap)
                leave(i);
        foreach (ref d; _devices)
            if (d.used && d.ap == ap)
                d = Device.init;
    }

    void clear()
    {
        this = typeof(this).init;
    }

    /// Notes that a device was heard through a client, or from the host.
    void learn(ubyte ap, ubyte via, ref const ubyte[6] mac)
    {
        if (!active || mac[0] & 1 || owner(ap, mac) != host)
            return;
        if (via != host && !bridges(via))
            return;
        if (auto d = find(ap, mac))
        {
            d.via = via;
            return;
        }
        _devices[_next] = Device(mac, ap, via, true);
        _next = cast(ubyte)((_next + 1) % _devices.length);
    }

    Route route(ubyte ap, ubyte from, ref const ubyte[6] to) const
    {
        immutable targets = clients(ap) & ~(from == host ? 0 : 1u << from);
        immutable others = targets & _bridges;
        if (to[0] & 1)
            return Route(others, targets != others || (targets == 0 && from == host), from != host);

        ubyte via = owner(ap, to);
        if (via == host)
        {
            const d = find(ap, to);
            if (!d || (d.via == host && from == host))
                return Route(others, from == host && !others, from != host);
            if (d.via == host)
                return Route(0, false, true);
            via = d.via;
        }
        if (via == from)
            return Route.init;
        return bridges(via) ? Route(1u << via) : Route(0, true);
    }

private:
    struct Client
    {
        ubyte[6] mac;
        ubyte ap;
        bool joined;
    }

    struct Device
    {
        ubyte[6] mac;
        ubyte ap;
        ubyte via;
        bool used;
    }

    Client[max_clients] _clients;
    Device[32] _devices;
    uint _bridges;
    ubyte _next;

    ubyte owner(ubyte ap, ref const ubyte[6] mac) const pure
    {
        foreach (i, ref c; _clients)
            if (c.joined && c.ap == ap && c.mac == mac)
                return cast(ubyte)i;
        return host;
    }

    uint clients(ubyte ap) const pure
    {
        uint mask;
        foreach (i, ref c; _clients)
            if (c.joined && c.ap == ap)
                mask |= 1u << i;
        return mask;
    }

    inout(Device)* find(ubyte ap, ref const ubyte[6] mac) inout pure return
    {
        foreach (ref d; _devices)
            if (d.used && d.ap == ap && d.mac == mac)
                return &d;
        return null;
    }
}

/// What a bridging station knows of its access point.
struct Uplink
{
nothrow @nogc:
    bool bridges;   // it sends frames with four addresses
    bool repeats;   // it says that it does so with every broadcast, so the ordinary ones are spare

    /// Notes a broadcast, which the access point may send back to all its clients.
    void sent(ref const ubyte[6] source, uint now_ms)
    {
        auto oldest = &_echoes[0];
        foreach (ref e; _echoes)
        {
            if (e.source == source)
            {
                oldest = &e;
                break;
            }
            if (now_ms - e.sent_ms > now_ms - oldest.sent_ms)
                oldest = &e;
        }
        *oldest = Echo(source, now_ms);
    }

    /// Whether to ignore an ordinary broadcast.
    bool spare(ref const ubyte[6] source, uint now_ms) const
    {
        if (repeats)
            return true;
        foreach (ref e; _echoes)
            if (e.source == source && now_ms - e.sent_ms < echo_ms)
                return true;
        return false;
    }

    /// Whether the same broadcast has just come in the other form. One that comes in a single form is never a copy.
    bool copied(const(ubyte)[] frame, bool has_four_addresses, uint now_ms)
    {
        const hash = fnv1a(frame);
        foreach (ref h; _heard)
            if (h.waiting && h.hash == hash && h.has_four_addresses != has_four_addresses && now_ms - h.heard_ms < copy_ms)
            {
                h.waiting = false;
                return true;
            }
        _heard[_next] = Heard(hash, now_ms, has_four_addresses, true);
        _next = cast(ubyte)((_next + 1) % _heard.length);
        return false;
    }

private:
    enum uint echo_ms = 1_000, copy_ms = 500;

    struct Echo
    {
        ubyte[6] source;
        uint sent_ms;
    }

    struct Heard
    {
        uint hash, heard_ms;
        bool has_four_addresses, waiting;
    }

    Echo[8] _echoes;
    Heard[16] _heard;
    ubyte _next;
}

private immutable ubyte[8] announcement_tag = [0x88, 0xb5, 'b', 'r', 'i', 'd', 'g', 'e'];

private ubyte announcement_kind(bool reply) pure
    => reply ? 2 : 1;

unittest
{
    alias Table = FourAddress!3;
    static ubyte[6] mac(ubyte n)
        => [2, 0, 0, 0, 0, n];
    immutable ubyte[6] everyone = 0xff, plain = mac(1), bridge = mac(2), other = mac(3), behind = mac(10), wired = mac(20);

    Table t;
    t.join(0, 0, plain);
    t.join(1, 0, bridge);
    assert(!t.active && t.route(0, Table.host, everyone) == Route(0, true, false));
    assert(t.route(0, 0, bridge) == Route(0, true, false) && t.route(0, 0, wired) == Route(0, false, true));
    assert(t.route(0, Table.host, wired) == Route(0, true, false));

    t.bridging(1);
    t.join(2, 1, other);
    assert(t.route(1, 2, everyone) == Route(0, false, true));   // nobody else to hear it
    t.bridging(2);
    assert(t.bridges(1) && !t.bridges(0) && *t.address(1) == bridge && !t.address(3));

    // Broadcasts reach both kinds of client, but never return to the sender.
    assert(t.route(0, Table.host, everyone) == Route(2, true, false));
    assert(t.route(0, 0, everyone) == Route(2, false, true));
    assert(t.route(0, 1, everyone) == Route(0, true, true));

    // An unknown device may be behind any bridge of the same access point.
    assert(t.route(0, 0, behind) == Route(2, false, true) && t.route(0, Table.host, behind) == Route(2, false, false));
    t.learn(0, 0, behind);
    assert(t.route(0, 0, behind) == Route(2, false, true));
    t.learn(0, 1, behind);
    assert(t.route(0, 0, behind) == Route(2, false, false) && t.route(0, 1, behind) == Route.init);
    assert(t.route(1, Table.host, behind) == Route(4, false, false));
    assert(t.route(0, Table.host, bridge) == Route(2, false, false) && t.route(0, 1, plain) == Route(0, true, false));

    t.learn(0, Table.host, wired);
    assert(t.route(0, 0, wired) == Route(0, false, true) && t.route(0, 1, wired) == Route(0, false, true));
    t.learn(0, Table.host, behind);
    assert(t.route(0, 1, behind) == Route(0, false, true));

    // A full table forgets the oldest device.
    t.learn(0, 1, behind);
    foreach (ubyte n; 100 .. 131)
        t.learn(0, 1, mac(n));
    assert(t.route(0, 0, mac(130)) == Route(2, false, false) && t.route(0, 0, behind) == Route(2, false, true));

    // A device that joins by itself is no longer behind the bridge.
    t.leave(0);
    t.join(0, 0, mac(130));
    assert(t.route(0, 1, mac(130)) == Route(0, true, false));
    t.leave(0);
    t.join(0, 0, plain);
    assert(t.route(0, 0, mac(130)) == Route(2, false, true));

    t.leave(1);
    assert(!t.address(1) && t.route(0, 0, mac(130)) == Route(0, false, true));
    t.clear();
    assert(!t.active);

    // The next network on a slot starts afresh, and the other one keeps what it learned.
    t.join(0, 0, plain);
    t.join(1, 0, bridge);
    t.join(2, 1, other);
    t.bridging(1);
    t.bridging(2);
    t.learn(0, Table.host, wired);
    t.learn(1, Table.host, wired);
    t.close(0);
    assert(!t.address(0) && !t.address(1) && t.route(1, 2, wired) == Route(0, false, true));
    t.join(0, 0, plain);
    t.join(1, 0, bridge);
    t.bridging(1);
    assert(t.route(0, 0, wired) == Route(2, false, true));

    // A device seen behind the host may have moved while nobody bridged.
    t.learn(0, Table.host, wired);
    t.leave(2);
    t.leave(1);
    t.join(1, 0, bridge);
    t.bridging(1);
    assert(t.route(0, 0, wired) == Route(2, false, true));
}

unittest
{
    static ubyte[6] mac(ubyte n)
        => [2, 0, 0, 0, 0, n];
    Uplink u;
    assert(!u.spare(mac(1), 5));
    u.sent(mac(1), uint.max - 10);
    assert(u.spare(mac(1), 5) && !u.spare(mac(2), 5) && !u.spare(mac(1), 2_000));

    // More senders than it holds push out the one heard from longest ago.
    foreach (ubyte n; 1 .. 9)
        u.sent(mac(n), 100 + n);
    u.sent(mac(1), 200);
    u.sent(mac(9), 201);
    assert(u.spare(mac(1), 202) && !u.spare(mac(2), 202) && u.spare(mac(3), 202) && u.spare(mac(9), 202));

    u.repeats = true;
    assert(u.spare(mac(2), 202));
}

unittest
{
    static immutable ubyte[4] first = [1, 2, 3, 4], second = [1, 2, 3, 5];
    static immutable ubyte[6] source = [2, 0, 0, 0, 0, 1];
    Uplink u;
    u.bridges = true;

    // One broadcast with four addresses says nothing of the next, which may only come as an ordinary frame.
    assert(!u.copied(first, true, 10) && !u.spare(source, 11) && !u.copied(second, false, 11));

    // Each pair counts once, whichever comes first.
    assert(u.copied(first, false, 12) && u.copied(second, true, 13));
    assert(!u.copied(first, false, 14) && !u.copied(first, false, 15));
    assert(u.copied(first, true, 16) && u.copied(first, true, 17) && !u.copied(first, true, 18));
    assert(!u.copied(first, false, 18 + 500));
}

unittest
{
    static immutable ubyte[6] ap = [2, 0, 0, 0, 0, 1], station = [2, 0, 0, 0, 0, 2];
    ubyte[60] frame = announcement(ap, station, false);
    assert(is_announcement(frame, false) && !is_announcement(frame, true) && frame[0 .. 6] == ap && frame[6 .. 12] == station);
    frame = announcement(station, ap, true);
    assert(is_announcement(frame, true) && !is_announcement(frame, false) && !is_announcement(frame[0 .. 14], true));
    frame[14 .. $] = 0;
    assert(!is_announcement(frame, true) && !is_announcement(frame, false));
}
