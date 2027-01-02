module urt.driver.four_address;

import urt.hash : fnv1a;
import urt.mem.alloc : alloc_array, free;

nothrow @nogc:

/// Where an access point's frame goes.
struct Route
{
    enum ushort nobody = 0xffff;

    ushort via = nobody; // send a four-address copy to this client
    bool bridges;       // or to every client that bridges, except the sender
    bool air;           // send as an ordinary frame
    bool host;          // pass to the access point's own interface

    /// Whether any client may be due a four-address copy.
    bool has_copies() const pure nothrow @nogc
        => bridges || via != nobody;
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
/// With many clients the tables grow with use, and there is none for devices while no client bridges.
struct FourAddress(ushort max_clients)
{
nothrow @nogc:
    static if (max_clients < ubyte.max)
        alias Id = ubyte;
    else
        alias Id = ushort;
    enum bool grows = max_clients >= ubyte.max;
    static assert(max_clients < host);

    enum Id host = Id.max;

    bool active() const pure
        => _bridges != 0;

    bool bridges(Id client) const pure
        => client < _clients.length && _clients[client].bridges;

    /// Whether a client is due a four-address copy of a frame that came from another one, or from the host.
    bool sends(ref const Route route, ubyte ap, Id from, Id client) const pure
        => client == route.via || (route.bridges && client != from && bridges(client) && _clients[client].ap == ap);

    const(ubyte)[6]* address(Id client) const pure return
        => client < _clients.length && _clients[client].joined ? &_clients[client].mac : null;

    ubyte access_point(Id client) const pure
        => address(client) ? _clients[client].ap : ubyte.max;

    void join(Id client, ubyte ap, ref const ubyte[6] mac)
    {
        leave(client);
        if (client >= max_clients)
            return;
        static if (grows)
        {
            if (!make_room(_clients, client + 1, max_clients))
                return;
        }
        if (auto d = find(ap, mac))
            *d = Device.init;
        _clients[client] = Client(mac, ap, true);
    }

    void bridging(Id client)
    {
        if (!address(client) || bridges(client))
            return;
        _clients[client].bridges = true;
        ++_bridges;
    }

    void leave(Id client)
    {
        if (client >= _clients.length)
            return;
        if (bridges(client))
            --_bridges;
        _clients[client] = Client.init;
        // Nothing is learned without a bridge, so what the host's devices do would go unnoticed.
        foreach (ref d; _devices)
            if (d.used && (d.via == client || !_bridges))
                d = Device.init;
        static if (grows)
        {
            // Bridges come and go rarely, so another is unlikely to need the room soon.
            if (!_bridges)
            {
                release(_devices);
                _next = 0;
            }
        }
    }

    /// An access point has closed. The next one may have other devices behind its host.
    void close(ubyte ap)
    {
        foreach (i, ref c; _clients)
            if (c.joined && c.ap == ap)
                leave(cast(Id)i);
        forget(ap);
    }

    /// The network behind the access point has changed, so any device may have moved.
    void forget(ubyte ap)
    {
        foreach (ref d; _devices)
            if (d.used && d.ap == ap)
                d = Device.init;
    }

    void clear()
    {
        static if (grows)
        {
            release(_clients);
            release(_devices);
        }
        this = typeof(this).init;
    }

    /// Notes that a device was heard through a client, or from the host.
    void learn(ubyte ap, Id via, ref const ubyte[6] mac)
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
        if (auto place = vacancy())
            *place = Device(mac, ap, via, true);
    }

    Route route(ubyte ap, Id from, ref const ubyte[6] to) const
    {
        if (!active && from == host)
            return Route(air: true);

        Id via = to[0] & 1 ? host : owner(ap, to);
        if (via == host)
        {
            const d = to[0] & 1 ? null : find(ap, to);
            if (d && d.via == host && from != host)
                return Route(host: true);
            if (!d || d.via == host)
            {
                bool bridged, plain;
                foreach (i, ref c; _clients)
                {
                    if (!c.joined || c.ap != ap || i == from)
                        continue;
                    bridged |= c.bridges;
                    plain |= !c.bridges;
                }
                const everyone = (to[0] & 1) && plain;
                return Route(bridges: bridged, air: everyone || (!bridged && from == host), host: from != host);
            }
            via = d.via;
        }
        if (via == from)
            return Route.init;
        return bridges(via) ? Route(via) : Route(air: true);
    }

private:
    struct Client
    {
        ubyte[6] mac;
        ubyte ap;
        bool joined, bridges;
    }

    struct Device
    {
        ubyte[6] mac;
        ubyte ap;
        Id via;
        bool used;
    }

    enum size_t max_devices = max_clients < 32 ? 32 : max_clients;

    static if (grows)
    {
        Client[] _clients;
        Device[] _devices;
    }
    else
    {
        Client[max_clients] _clients;
        Device[max_devices] _devices;
    }
    Id _bridges, _next;

    static bool make_room(T)(ref T[] table, size_t needed, size_t most)
    {
        if (needed <= table.length)
            return true;
        size_t size = table.length ? table.length * 2 : 8;
        while (size < needed)
            size *= 2;
        auto more = alloc_array!T(size < most ? size : most);
        if (!more)
            return false;
        more[0 .. table.length] = table[];
        release(table);
        table = more;
        return true;
    }

    static void release(T)(ref T[] table)
    {
        if (table)
            free(table);
        table = null;
    }

    // A free place, or the one of the device that was learned first.
    Device* vacancy()
    {
        foreach (ref d; _devices)
            if (!d.used)
                return &d;
        static if (grows)
        {
            const size_t used = _devices.length;
            if (used < max_devices && make_room(_devices, used + 1, max_devices))
                return &_devices[used];
            if (!used)
                return null;
        }
        auto oldest = &_devices[_next];
        _next = cast(Id)((_next + 1) % _devices.length);
        return oldest;
    }

    Id owner(ubyte ap, ref const ubyte[6] mac) const pure
    {
        foreach (i, ref c; _clients)
            if (c.joined && c.ap == ap && c.mac == mac)
                return cast(Id)i;
        return host;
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

    // Which clients get a four-address copy, one bit each, then the other two places a frame can go.
    bool gives(ubyte ap, ubyte from, ubyte[6] to, uint copies, bool air, bool host)
    {
        const r = t.route(ap, from, to);
        uint found;
        foreach (ubyte i; 0 .. 3)
            found |= t.sends(r, ap, from, i) << i;
        return found == copies && (!copies || r.has_copies) && r.air == air && r.host == host;
    }

    t.join(0, 0, plain);
    t.join(1, 0, bridge);
    assert(!t.active && gives(0, Table.host, everyone, 0, true, false));
    assert(gives(0, 0, bridge, 0, true, false) && gives(0, 0, wired, 0, false, true));
    assert(gives(0, Table.host, wired, 0, true, false));

    t.bridging(1);
    t.join(2, 1, other);
    assert(gives(1, 2, everyone, 0, false, true));   // nobody else to hear it
    t.bridging(2);
    assert(t.bridges(1) && !t.bridges(0) && *t.address(1) == bridge && !t.address(3));

    // Broadcasts reach both kinds of client, but never return to the sender.
    assert(gives(0, Table.host, everyone, 2, true, false));
    assert(gives(0, 0, everyone, 2, false, true));
    assert(gives(0, 1, everyone, 0, true, true));

    // An unknown device may be behind any bridge of the same access point.
    assert(gives(0, 0, behind, 2, false, true) && gives(0, Table.host, behind, 2, false, false));
    t.learn(0, 0, behind);
    assert(gives(0, 0, behind, 2, false, true));
    t.learn(0, 1, behind);
    assert(gives(0, 0, behind, 2, false, false) && gives(0, 1, behind, 0, false, false));
    assert(gives(1, Table.host, behind, 4, false, false));
    assert(gives(0, Table.host, bridge, 2, false, false) && gives(0, 1, plain, 0, true, false));

    t.learn(0, Table.host, wired);
    assert(gives(0, 0, wired, 0, false, true) && gives(0, 1, wired, 0, false, true));
    t.learn(0, Table.host, behind);
    assert(gives(0, 1, behind, 0, false, true));

    // A full table forgets the oldest device.
    t.learn(0, 1, behind);
    foreach (ubyte n; 100 .. 131)
        t.learn(0, 1, mac(n));
    assert(gives(0, 0, mac(130), 2, false, false) && gives(0, 0, behind, 2, false, true));

    // A device that joins by itself is no longer behind the bridge.
    t.leave(0);
    t.join(0, 0, mac(130));
    assert(gives(0, 1, mac(130), 0, true, false));
    t.leave(0);
    t.join(0, 0, plain);
    assert(gives(0, 0, mac(130), 2, false, true));

    t.leave(1);
    assert(!t.address(1) && gives(0, 0, mac(130), 0, false, true));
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
    assert(!t.address(0) && !t.address(1) && gives(1, 2, wired, 0, false, true));
    t.join(0, 0, plain);
    t.join(1, 0, bridge);
    t.bridging(1);
    assert(gives(0, 0, wired, 2, false, true));

    // Forgetting one network's devices keeps its clients and the other network
    t.learn(0, 1, behind);
    t.learn(0, Table.host, wired);
    assert(gives(0, 0, behind, 2, false, false) && gives(0, 0, wired, 0, false, true));
    t.forget(0);
    assert(t.bridges(1) && gives(0, 0, behind, 2, false, true) && gives(0, 0, wired, 2, false, true));
    assert(gives(1, 2, wired, 0, false, true));

    // A device seen behind the host may have moved while nobody bridged.
    t.learn(0, Table.host, wired);
    t.leave(2);
    t.leave(1);
    t.join(1, 0, bridge);
    t.bridging(1);
    assert(gives(0, 0, wired, 2, false, true));
}

unittest
{
    // More clients than a byte can number.
    __gshared FourAddress!300 t;
    foreach (ushort i; 0 .. 300)
    {
        immutable ubyte[6] mac = [2, 0, 0, 0, cast(ubyte)(i >> 8), cast(ubyte)i];
        t.join(i, 0, mac);
        assert(t._clients.length > i && (i >= 150 || t._clients.length <= 256) && (t._devices.length != 0) == (i != 0));
        t.bridging(i);
        immutable ubyte[6] device = [2, 2, 0, 0, cast(ubyte)(i >> 8), cast(ubyte)i];
        t.learn(0, i, device);
        assert(t.route(0, t.host, device).via == i);
    }
    assert(t._clients.length == 300 && t._devices.length == 300);

    // The table is full, so this pushes out the first device.
    immutable ubyte[6] last = [2, 0, 0, 0, 1, 43], behind = [2, 1, 0, 0, 0, 0];
    t.learn(0, 299, behind);
    assert(t.route(0, 255, behind).via == 299 && t.route(0, t.host, last).via == 299 && t.route(0, 299, behind) == Route.init);
    immutable ubyte[6] first = [2, 2, 0, 0, 0, 0], second = [2, 2, 0, 0, 0, 1];
    assert(t.route(0, t.host, first).bridges && t.route(0, t.host, second).via == 1);

    foreach (ushort i; 0 .. 300)
        t.leave(i);
    assert(!t.active && !t._devices.length && t._clients.length == 300);
    t.clear();
    assert(!t._clients.length);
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
