module urt.inet;

import urt.conv;
import urt.endian;
import urt.meta.nullable;
import urt.string.format;
import urt.util : clz;

nothrow @nogc:


enum AddressFamily : byte
{
    unknown = -1,
    unspecified = 0,
    unix,
    ipv4,
    ipv6,
    ether,
    link,       // point-to-point: a port on the interface scope_id names
}

enum WellKnownPort : ushort
{
    Auto    = 0,
    FTP     = 21,
    SSH     = 22,
    Telnet  = 23,
    DNS     = 53,
    DHCP    = 67,
    HTTP    = 80,
    NTP     = 123,
    SNMP    = 161,
    HTTPS   = 443,
    MQTT    = 1883,
    MDNS    = 5353,
}

enum IPAddr IPAddrLit(string addr) = () { IPAddr a; size_t taken = a.fromString(addr); assert(taken == addr.length, "Not an ipv4 address"); return a; }();
enum IPv6Addr IPv6AddrLit(string addr) = () { IPv6Addr a; size_t taken = a.fromString(addr); assert(taken == addr.length, "Not an ipv6 address"); return a; }();

struct IPAddr
{
nothrow @nogc:

    enum type_name = "ipv4";

    enum any       = IPAddr(0, 0, 0, 0);
    enum loopback  = IPAddr(127, 0, 0, 1);
    enum broadcast = IPAddr(255, 255, 255, 255);
    enum none      = IPAddr(255, 255, 255, 255);

    union {
        uint address;
        ubyte[4] b;
    }

    this(ubyte[4] b...) pure
    {
        this.b = b;
    }

    bool is_multicast() const pure
        => (b[0] & 0xF0) == 224;
    bool is_loopback() const pure
        => b[0] == 127;
    bool is_link_local() const pure
        => (b[0] == 169 && b[1] == 254);
    bool is_private() const pure
        => (b[0] == 192 && b[1] == 168) || b[0] == 10 || (b[0] == 172 && (b[1] & 0xF) == 16);

    bool opCast(T : bool)() const pure
        => address != 0;

    bool opEquals(ref const IPAddr rhs) const pure
        => address == rhs.address;

    bool opEquals(const(ubyte)[4] bytes) const pure
        => b == bytes;

    int opCmp(ref const IPAddr rhs) const pure
    {
        uint a = loadBigEndian(&address), b = loadBigEndian(&rhs.address);
        if (a < b)
            return -1;
        else if (a > b)
            return 1;
        return 0;
    }

    IPAddr opUnary(string op : "~")() const pure
    {
        IPAddr r;
        r.address = ~address;
        return r;
    }

    IPAddr opBinary(string op)(const IPAddr rhs) const pure
        if (op == "&" || op == "|" || op == "^")
    {
        IPAddr r;
        r.address = mixin("address" ~ op ~ "rhs.address");
        return r;
    }

    void opOpAssign(string op)(const IPAddr rhs) pure
        if (op == "&" || op == "|" || op == "^")
    {
        address = mixin("address" ~ op ~ "rhs.address");
    }

    size_t toHash() const pure
    {
        import urt.hash : fnv1a, fnv1a64;
        static if (size_t.sizeof > 4)
            return fnv1a64(b[]);
        else
            return fnv1a(b[]);
    }

    ptrdiff_t toString(char[] buffer, const(char)[], const(FormatArg)[]) const pure
    {
        char[15] stack_buffer = void;
        char[] tmp = buffer.length < stack_buffer.sizeof ? stack_buffer : buffer;
        size_t offset = 0;
        for (int i = 0; i < 4; i++)
        {
            if (i > 0)
                tmp[offset++] = '.';
            offset += b[i].format_uint(tmp[offset..$]);
        }

        if (buffer.ptr && tmp.ptr == stack_buffer.ptr)
        {
            if (buffer.length < offset)
                return -1;
            buffer[0 .. offset] = tmp[0 .. offset];
        }
        return offset;
    }

    ptrdiff_t fromString(const(char)[] s)
    {
        ubyte[4] t;
        size_t offset = 0, len;
        ulong i = s[offset..$].parse_uint(&len);
        offset += len;
        if (len == 0 || i > 255 || s.length < offset + 1 || s[offset++] != '.')
            return -1;
        t[0] = cast(ubyte)i;
        i = s[offset..$].parse_uint(&len);
        offset += len;
        if (len == 0 || i > 255 || s.length < offset + 1 || s[offset++] != '.')
            return -1;
        t[1] = cast(ubyte)i;
        i = s[offset..$].parse_uint(&len);
        offset += len;
        if (len == 0 || i > 255 || s.length < offset + 1 || s[offset++] != '.')
            return -1;
        t[2] = cast(ubyte)i;
        i = s[offset..$].parse_uint(&len);
        offset += len;
        if (len == 0 || i > 255)
            return -1;
        t[3] = cast(ubyte)i;
        b = t;
        return offset;
    }

    version (Windows)
    {
        auto __debugOverview()
        {
            import urt.mem;
            char[] buffer = debug_alloc!char(15);
            ptrdiff_t len = toString(buffer, null, null);
            return buffer[0 .. len];
        }
        auto __debugExpanded() => b[];
    }
}


struct IPv6Addr
{
nothrow @nogc:

    enum type_name = "ipv6";

    enum any                = IPv6Addr(0, 0, 0, 0, 0, 0, 0, 0);
    enum loopback           = IPv6Addr(0, 0, 0, 0, 0, 0, 0, 1);
    enum linkLocal_allNodes = IPv6Addr(0xFF02, 0, 0, 0, 0, 0, 0, 1);
    enum linkLocal_routers  = IPv6Addr(0xFF02, 0, 0, 0, 0, 0, 0, 2);

    ushort[8] s;

    this(ushort[8] s...) pure
    {
        this.s = s;
    }

    bool is_global() const pure
        => (s[0] & 0xE000) == 0x2000;
    bool is_link_local() const pure
        => (s[0] & 0xFFC0) == 0xFE80;
    bool is_multicast() const pure
        => (s[0] & 0xFF00) == 0xFF00;
    bool is_unique_local() const pure
        => (s[0] & 0xFE00) == 0xFC00;
    bool is_link_scoped() const pure
        => is_link_local || (is_multicast && ((s[0] & 0xF) == 1 || (s[0] & 0xF) == 2));

    bool opCast(T : bool)() const pure
        => (s[0] | s[1] | s[2] | s[3] | s[4] | s[5] | s[6] | s[7]) != 0;

    bool opEquals(ref const IPv6Addr rhs) const pure
        => s == rhs.s;

    bool opEquals(const(ushort)[8] words) const pure
        => s == words;

    int opCmp(ref const IPv6Addr rhs) const pure
    {
        for (int i = 0; i < 8; i++)
        {
            if (s[i] < rhs.s[i])
                return -1;
            else if (s[i] > rhs.s[i])
                return 1;
        }
        return 0;
    }

    IPv6Addr opUnary(string op : "~")() const pure
    {
        IPv6Addr r;
        foreach (i; 0..8)
            r.s[i] = cast(ushort)~s[i];
        return r;
    }

    IPv6Addr opBinary(string op)(const IPv6Addr rhs) const pure
        if (op == "&" || op == "|" || op == "^")
    {
        IPv6Addr t;
        foreach (i, v; s)
            t.s[i] = mixin("v " ~ op ~ " rhs.s[i]");
        return t;
    }

    void opOpAssign(string op)(const IPv6Addr rhs) pure
        if (op == "&" || op == "|" || op == "^")
    {
        foreach (i, v; s)
            this = mixin("this " ~ op ~ " rhs");
    }

    size_t toHash() const pure
    {
        import urt.hash : fnv1a, fnv1a64;
        static if (size_t.sizeof > 4)
            return fnv1a64(cast(ubyte[])s[]);
        else
            return fnv1a(cast(ubyte[])s[]);
    }

    ptrdiff_t toString(char[] buffer, const(char)[] format, const(FormatArg)[] format_args) const pure
    {
        import urt.string.ascii;

        // find consecutive zeroes...
        int skip_from = 0;
        int[8] z;
        for (int i = 0; i < 8; i++)
        {
            if (s[i] == 0)
            {
                for (int j = i - 1; j >= 0; --j)
                {
                    if (z[j] != 0)
                    {
                        ++z[j];
                        if (z[j] > z[skip_from])
                            skip_from = j;
                    }
                    else
                        break;
                }
                z[i] = 1;
                if (z[i] > z[skip_from])
                    skip_from = i;
            }
        }

        // write the string to a temp buffer
        char[39] tmp;
        size_t offset = 0;
        for (int i = 0; i < 8;)
        {
            if (i > 0)
                tmp[offset++] = ':';
            if (z[skip_from] > 1 && i == skip_from)
            {
                if (i == 0)
                    tmp[offset++] = ':';
                i += z[skip_from];
                if (i == 8)
                    tmp[offset++] = ':';
                continue;
            }
            offset += s[i].format_uint(tmp[offset..$], 16);
            ++i;
        }

        if (buffer.ptr)
        {
            if (buffer.length < offset)
                return -1;
            foreach (i, c; tmp[0 .. offset])
                buffer[i] = c.to_lower;
        }
        return offset;
    }

    ptrdiff_t fromString(const(char)[] str)
    {
        ushort[8][2] t = void;
        ubyte[2] count;
        int part = 0;

        size_t offset = 0, len;
        while (offset < str.length)
        {
            if (offset < str.length - 1 && str[offset] == ':' && str[offset + 1] == ':')
            {
                if (part != 0)
                    return -1;
                part = 1;
                offset += 2;
                if (offset == str.length)
                    break;
            }
            else if (count[part] > 0)
            {
                if (str[offset] != ':')
                    break;
                if (++offset == str.length)
                    return -1;
            }
            if (str[offset] == ':')
                return -1;
            ulong i = str[offset..$].parse_uint(&len, 16);
            if (len == 0)
                break;
            if (i > ushort.max || count[0] + count[1] == 8)
                return -1;
            t[part][count[part]++] = cast(ushort)i;
            offset += len;
        }
        if (part == 0 && count[0] != 8)
            return -1;

        s[0 .. count[0]] = t[0][0 .. count[0]];
        s[count[0] .. 8 - count[1]] = 0;
        s[8 - count[1] .. 8] = t[1][0 .. count[1]];
        return offset;
    }

    version (Windows)
    {
        auto __debugOverview()
        {
            import urt.mem;
            char[] buffer = debug_alloc!char(39);
            ptrdiff_t len = toString(buffer, null, null);
            return buffer[0 .. len];
        }
        auto __debugExpanded() => s[];
    }
}

struct IPNetworkAddress
{
nothrow @nogc:

    enum type_name = "ipv4nwk";

    enum multicast = IPNetworkAddress(IPAddr(224, 0, 0, 0), 4);
    enum loopback  = IPNetworkAddress(IPAddr(127, 0, 0, 0), 8);
    enum linklocal = IPNetworkAddress(IPAddr(169, 254, 0, 0), 16);
    enum private_a = IPNetworkAddress(IPAddr(10, 0, 0, 0), 8);
    enum private_b = IPNetworkAddress(IPAddr(172, 16, 0, 0), 12);
    enum private_c = IPNetworkAddress(IPAddr(192, 168, 0, 0), 16);
    // TODO: ya know, this is gonna align to 4-bytes anyway...
    //       we could store the actual mask in the native endian, and then clz to recover the prefix len in one opcode

    IPAddr addr;
    IPAddr mask;

    ubyte prefix_len() @property const pure
        => clz(~loadBigEndian(&mask.address));
    void prefix_len(ubyte len) @property pure
    {
        if (len == 0)
            mask.address = 0;
        else
            storeBigEndian(&mask.address, 0xFFFFFFFF << (32 - len));
    }

    this(IPAddr addr, ubyte prefix_len)
    {
        this.addr = addr;
        this.prefix_len = prefix_len;
    }

    IPAddr net_mask() const pure
        => mask;

    bool contains(IPAddr ip) const pure
        => (ip & mask) == get_network();

    IPAddr get_network() const pure
        => addr & mask;
    IPAddr get_local() const pure
        => addr & ~mask;

    size_t toHash() const pure
        => addr.toHash() ^ prefix_len;

    ptrdiff_t toString(char[] buffer, const(char)[] format, const(FormatArg)[] format_args) const pure
    {
        char[18] stack_buffer = void;
        char[] tmp = buffer.length < stack_buffer.sizeof ? stack_buffer : buffer;

        size_t offset = addr.toString(tmp, null, null);
        tmp[offset++] = '/';
        offset += prefix_len.format_uint(tmp[offset..$]);

        if (buffer.ptr && tmp.ptr == stack_buffer.ptr)
        {
            if (buffer.length < offset)
                return -1;
            buffer[0 .. offset] = tmp[0 .. offset];
        }
        return offset;
    }

    ptrdiff_t fromString(const(char)[] s)
    {
        IPAddr a;
        ptrdiff_t taken = a.fromString(s);
        if (taken < 0 || s.length <= taken + 1 || s[taken++] != '/')
            return -1;
        size_t t;
        ulong plen = s[taken..$].parse_uint(&t);
        if (t == 0 || plen > 32)
            return -1;
        addr = a;
        prefix_len = cast(ubyte)plen;
        return taken + t;
    }

    version (Windows)
    {
        auto __debugOverview()
        {
            import urt.mem;
            char[] buffer = debug_alloc!char(18);
            ptrdiff_t len = toString(buffer, null, null);
            return buffer[0 .. len];
        }
    }
}

struct IPv6NetworkAddress
{
nothrow @nogc:

    enum type_name = "ipv6nwk";

    enum global      = IPv6NetworkAddress(IPv6Addr(0x2000, 0, 0, 0, 0, 0, 0, 0), 3);
    enum linklocal   = IPv6NetworkAddress(IPv6Addr(0xFE80, 0, 0, 0, 0, 0, 0, 0), 10);
    enum multicast   = IPv6NetworkAddress(IPv6Addr(0xFF00, 0, 0, 0, 0, 0, 0, 0), 8);
    enum uniquelocal = IPv6NetworkAddress(IPv6Addr(0xFC00, 0, 0, 0, 0, 0, 0, 0), 7);

    IPv6Addr addr;
    ubyte prefix_len;

    this(IPv6Addr addr, ubyte prefix_len)
    {
        this.addr = addr;
        this.prefix_len = prefix_len;
    }

    IPv6Addr net_mask() const pure
    {
        IPv6Addr r;
        int i, j = prefix_len / 16;
        while (i < j) r.s[i++] = 0xFFFF;
        if (j < 8)
        {
            r.s[i++] = cast(ushort)(0xFFFF << (16 - (prefix_len % 16)));
            while (i < 8) r.s[i++] = 0;
        }
        return r;
    }

    bool contains(IPv6Addr ip) const pure
    {
        uint n = prefix_len / 16;
        uint i = 0;
        for (; i < n; ++i)
            if (ip.s[i] != addr.s[i])
                return false;
        if (prefix_len % 16)
        {
            uint s = 16 - (prefix_len % 16);
            if (ip.s[i] >> s != addr.s[i] >> s)
                return false;
        }
        return true;
    }

    IPv6Addr get_network() const pure
        => addr & net_mask();
    IPv6Addr get_local() const pure
        => addr & ~net_mask();

    size_t toHash() const pure
        => addr.toHash() ^ prefix_len;

    ptrdiff_t toString(char[] buffer, const(char)[] format, const(FormatArg)[] format_args) const pure
    {
        char[42] stack_buffer = void;
        char[] tmp = buffer.length < stack_buffer.sizeof ? stack_buffer : buffer;

        size_t offset = addr.toString(tmp, null, null);
        tmp[offset++] = '/';
        offset += prefix_len.format_uint(tmp[offset..$]);

        if (buffer.ptr && tmp.ptr == stack_buffer.ptr)
        {
            if (buffer.length < offset)
                return -1;
            buffer[0 .. offset] = tmp[0 .. offset];
        }
        return offset;
    }

    ptrdiff_t fromString(const(char)[] s)
    {
        IPv6Addr a;
        ptrdiff_t taken = a.fromString(s);
        if (taken < 0 || s.length <= taken + 1 || s[taken++] != '/')
            return -1;
        size_t t;
        ulong plen = s[taken..$].parse_uint(&t);
        if (t == 0 || plen > 128)
            return -1;
        addr = a;
        prefix_len = cast(ubyte)plen;
        return taken + t;
    }

    version (Windows)
    {
        auto __debugOverview()
        {
            import urt.mem;
            char[] buffer = debug_alloc!char(42);
            ptrdiff_t len = toString(buffer, null, null);
            return buffer[0 .. len];
        }
    }
}

struct MulticastGroup
{
    IPAddr address;
    IPAddr iface;
}

struct MulticastGroup6
{
    IPv6Addr address;
    uint scope_id;
}


// zone ids are the application's; without a provider they are the host stack's interface indices
struct InetScopeProvider
{
nothrow @nogc:
    bool function(AddressFamily family, uint scope_id, out uint native) to_native;
    uint function(AddressFamily family, uint native) from_native;
    const(char)[] function(uint scope_id, char[] buffer) name;
    uint function(const(char)[] zone) parse;
}

void register_inet_scope_provider(const(InetScopeProvider)* provider)
{
    _scope_provider = provider;
}

bool inet_scope_to_native(AddressFamily family, uint scope_id, out uint native)
{
    if (scope_id == 0)
        return true;
    if (!_scope_provider)
    {
        native = scope_id;
        return true;
    }
    return _scope_provider.to_native(family, scope_id, native);
}

// a provider must give every host index an identity; zero would erase a zone that was on the wire
uint inet_scope_from_native(AddressFamily family, uint native)
{
    if (native == 0 || !_scope_provider)
        return native;
    uint scope_id = _scope_provider.from_native(family, native);
    assert(scope_id != 0, "scope provider dropped a host interface index");
    return scope_id;
}

ptrdiff_t inet_scope_name(uint scope_id, char[] buffer)
{
    if (_scope_provider)
    {
        const(char)[] name = _scope_provider.name(scope_id, buffer);
        if (name.length)
        {
            if (name.ptr !is buffer.ptr)
            {
                if (buffer.length < name.length)
                    return -1;
                buffer[0 .. name.length] = name[];
            }
            return name.length;
        }
    }
    uint native;
    if (!inet_scope_to_native(AddressFamily.ipv6, scope_id, native))
        return -1;
    return native.format_uint(buffer);
}

ptrdiff_t inet_scope_parse(const(char)[] s, out uint scope_id)
{
    import urt.string.ascii : is_alpha_numeric;

    size_t len = 0;
    while (len < s.length && (s[len].is_alpha_numeric || s[len] == '-' || s[len] == '.' || s[len] == '_' || s[len] == '~'))
        ++len;
    if (len == 0)
        return -1;
    const(char)[] number = s[0 .. len];
    bool success;
    int native = parse_int_fast(number, success);
    if (success && number.length == 0)
    {
        if (native <= 0)
            return -1;
        scope_id = inet_scope_from_native(AddressFamily.ipv6, cast(uint)native);
        return len;
    }
    if (!_scope_provider)
        return -1;
    scope_id = _scope_provider.parse(s[0 .. len]);
    if (scope_id == 0)
        return -1;
    return len;
}


struct InetAddress
{
nothrow @nogc:

    enum type_name = "inetaddr";

    struct IPv4
    {
        IPAddr addr;
        ushort port;
    }
    struct IPv6
    {
        IPv6Addr addr;
        ushort port;
        uint flow_info;
        uint scope_id;
    }
    struct Ether
    {
        ubyte[6] addr;
        ushort port;
        uint scope_id;
    }
    struct Link
    {
        ushort port;
        uint scope_id;
    }
    union Addr
    {
        IPv4 ipv4;
        IPv6 ipv6;
        Ether ether;
        Link link;
    }

    AddressFamily family;
    Addr _a;

    this(IPAddr addr, ushort port)
    {
        family = AddressFamily.ipv4;
        this._a.ipv4.addr = addr;
        this._a.ipv4.port = port;
    }

    this(IPv6Addr addr, ushort port, int flow_info = 0, uint scope_id = 0)
    {
        family = AddressFamily.ipv6;
        this._a.ipv6.addr = addr;
        this._a.ipv6.port = port;
        this._a.ipv6.flow_info = flow_info;
        this._a.ipv6.scope_id = scope_id;
    }

    this(const ubyte[6] mac, ushort port, uint scope_id = 0)
    {
        family = AddressFamily.ether;
        this._a.ether.addr = mac;
        this._a.ether.port = port;
        this._a.ether.scope_id = scope_id;
    }

    static InetAddress link(uint scope_id, ushort port) pure
    {
        InetAddress a;
        a.family = AddressFamily.link;
        a._a.link.port = port;
        a._a.link.scope_id = scope_id;
        return a;
    }

    inout(IPv4)* as_ipv4() inout pure
        => family == AddressFamily.ipv4 ? &_a.ipv4 : null;

    inout(IPv6)* as_ipv6() inout pure
        => family == AddressFamily.ipv6 ? &_a.ipv6 : null;

    inout(Ether)* as_ether() inout pure
        => family == AddressFamily.ether ? &_a.ether : null;

    inout(Link)* as_link() inout pure
        => family == AddressFamily.link ? &_a.link : null;

    ushort port() const pure
    {
        switch (family)
        {
            case AddressFamily.ipv4:  return _a.ipv4.port;
            case AddressFamily.ipv6:  return _a.ipv6.port;
            case AddressFamily.ether: return _a.ether.port;
            case AddressFamily.link:  return _a.link.port;
            default:                  return 0;
        }
    }

    void port(ushort value) pure
    {
        switch (family)
        {
            case AddressFamily.ipv4:  _a.ipv4.port = value;  break;
            case AddressFamily.ipv6:  _a.ipv6.port = value;  break;
            case AddressFamily.ether: _a.ether.port = value; break;
            case AddressFamily.link:  _a.link.port = value;  break;
            default:                  break;
        }
    }

    bool addr_any() const pure
    {
        switch (family)
        {
            case AddressFamily.ipv4:  return _a.ipv4.addr == IPAddr.any;
            case AddressFamily.ipv6:  return _a.ipv6.addr == IPv6Addr.any;
            case AddressFamily.ether:
                foreach (x; _a.ether.addr)
                {
                    if (x)
                        return false;
                }
                return true;
            case AddressFamily.link:
                return _a.link.scope_id == 0;
            default:
                return true;
        }
    }

    bool same_addr(ref const InetAddress rhs) const pure
    {
        if (family != rhs.family)
            return false;
        switch (family)
        {
            case AddressFamily.ipv4:  return _a.ipv4.addr == rhs._a.ipv4.addr;
            case AddressFamily.ipv6:  return _a.ipv6.addr == rhs._a.ipv6.addr;
            case AddressFamily.ether: return _a.ether.addr == rhs._a.ether.addr;
            case AddressFamily.link:  return _a.link.scope_id == rhs._a.link.scope_id;
            default:                  return true;
        }
    }

    bool opCast(T : bool)() const pure
        => family > AddressFamily.Unspecified;

    bool opEquals(ref const InetAddress rhs) const pure
    {
        if (family != rhs.family)
            return false;
        switch (family)
        {
            case AddressFamily.ipv4:
                return _a.ipv4 == rhs._a.ipv4;
            case AddressFamily.ipv6:
                return _a.ipv6 == rhs._a.ipv6;
            case AddressFamily.ether:
                return _a.ether == rhs._a.ether;
            case AddressFamily.link:
                return _a.link == rhs._a.link;
            default:
                return true;
        }
    }

    int opCmp(ref const InetAddress rhs) const pure
    {
        if (family != rhs.family)
            return family < rhs.family ? -1 : 1;
        switch (family)
        {
            case AddressFamily.ipv4:
                int c = _a.ipv4.addr.opCmp(rhs._a.ipv4.addr);
                return c != 0 ? c : _a.ipv4.port - rhs._a.ipv4.port;
            case AddressFamily.ipv6:
                int c = _a.ipv6.addr.opCmp(rhs._a.ipv6.addr);
                if (c != 0)
                    return c;
                if (_a.ipv6.port == rhs._a.ipv6.port)
                {
                    if (_a.ipv6.flow_info == rhs._a.ipv6.flow_info)
                        return (_a.ipv6.scope_id > rhs._a.ipv6.scope_id) - (_a.ipv6.scope_id < rhs._a.ipv6.scope_id);
                    return _a.ipv6.flow_info - rhs._a.ipv6.flow_info;
                }
                return _a.ipv6.port - rhs._a.ipv6.port;
            case AddressFamily.ether:
                foreach (i; 0 .. 6)
                {
                    int c = _a.ether.addr[i] - rhs._a.ether.addr[i];
                    if (c != 0)
                        return c;
                }
                if (_a.ether.port == rhs._a.ether.port)
                    return (_a.ether.scope_id > rhs._a.ether.scope_id) - (_a.ether.scope_id < rhs._a.ether.scope_id);
                return _a.ether.port - rhs._a.ether.port;
            case AddressFamily.link:
                if (_a.link.scope_id == rhs._a.link.scope_id)
                    return _a.link.port - rhs._a.link.port;
                return _a.link.scope_id > rhs._a.link.scope_id ? 1 : -1;
            default:
                return 0;
        }
        return 0;
    }

    size_t toHash() const pure
    {
        if (family == AddressFamily.ipv4)
            return _a.ipv4.addr.toHash() ^ _a.ipv4.port;
        if (family == AddressFamily.ether)
        {
            ulong a = 0;
            foreach (i, x; _a.ether.addr)
                a |= ulong(x) << (i * 8);
            return cast(size_t)(a * 0x9E3779B97F4A7C15) ^ _a.ether.port ^ (size_t(_a.ether.scope_id) << 16);
        }
        if (family == AddressFamily.link)
            return _a.link.port ^ (size_t(_a.link.scope_id) << 16);
        return _a.ipv6.addr.toHash() ^ _a.ipv6.port ^ (size_t(_a.ipv6.scope_id) << 16);
    }

    ptrdiff_t toString(char[] buffer, const(char)[] format, const(FormatArg)[] format_args) const
    {
        char[112] stack_buffer = void;
        char[] tmp = buffer.length < stack_buffer.sizeof ? stack_buffer : buffer;

        size_t offset = void;
        if (family == AddressFamily.ipv4)
        {
            offset = _a.ipv4.addr.toString(tmp, null, null);
            tmp[offset++] = ':';
            offset += _a.ipv4.port.format_uint(tmp[offset..$]);
        }
        else if (family == AddressFamily.ether)
        {
            import urt.string.ascii : hex_digits;
            tmp[0] = '[';
            offset = 1;
            foreach (i, x; _a.ether.addr)
            {
                if (i > 0)
                    tmp[offset++] = ':';
                tmp[offset++] = hex_digits[x >> 4];
                tmp[offset++] = hex_digits[x & 0xF];
            }
            tmp[offset++] = ']';
            tmp[offset++] = ':';
            offset += _a.ether.port.format_uint(tmp[offset..$]);
        }
        else if (family == AddressFamily.link)
        {
            tmp[0] = '%';
            ptrdiff_t zone = inet_scope_name(_a.link.scope_id, tmp[1 .. $ - 6]);
            if (zone < 0)
                return -1;
            offset = 1 + zone;
            tmp[offset++] = ':';
            offset += _a.link.port.format_uint(tmp[offset..$]);
        }
        else
        {
            tmp[0] = '[';
            offset = 1 + _a.ipv6.addr.toString(tmp[1 .. $], null, null);
            if (_a.ipv6.scope_id)
            {
                tmp[offset++] = '%';
                ptrdiff_t zone = inet_scope_name(_a.ipv6.scope_id, tmp[offset .. $ - 7]);
                if (zone < 0)
                    return -1;
                offset += zone;
            }
            tmp[offset++] = ']';
            tmp[offset++] = ':';
            offset += _a.ipv6.port.format_uint(tmp[offset..$]);
        }

        if (buffer.ptr && tmp.ptr == stack_buffer.ptr)
        {
            if (buffer.length < offset)
                return -1;
            buffer[0 .. offset] = tmp[0 .. offset];
        }
        return offset;
    }

    ptrdiff_t fromString(const(char)[] s)
    {
        AddressFamily af;
        IPAddr a4 = void;
        IPv6Addr a6 = void;
        ubyte[6] eth_a = void;
        ushort port = 0;
        uint scope_id = 0;
        ptrdiff_t taken = 0;

        // take address
        if (s.length >= 4 && (s[1] == '.' || s[2] == '.' || s[3] == '.'))
            af = AddressFamily.ipv4;
        else
            af = AddressFamily.ipv6;
        if (af == AddressFamily.ipv4)
        {
            taken = a4.fromString(s);
            if (taken < 0)
                return -1;
        }
        else
        {
            if (s.length > 0 && s[0] == '[')
                ++taken;
            ptrdiff_t t = a6.fromString(s[taken..$]);
            if (t < 0)
            {
                t = parse_mac(s[taken..$], eth_a);
                if (t < 0)
                    return -1;
                af = AddressFamily.ether;
            }
            else if (taken + t < s.length && s[taken + t] == '%')
            {
                ptrdiff_t zone = inet_scope_parse(s[taken + t + 1 .. $], scope_id);
                if (zone < 0)
                    return -1;
                t += 1 + zone;
            }
            if (s[0] == '[' && (s.length < t + 2 || s[t + taken++] != ']'))
                return -1;
            taken += t;
        }

        // take port
        if (s.length > taken && s[taken] == ':')
        {
            size_t t;
            ulong p = s[++taken..$].parse_uint(&t);
            if (t == 0 || p > ushort.max)
                return -1;
            taken += t;
            port = cast(ushort)p;
        }

        // success! store results..
        family = af;
        if (af == AddressFamily.ipv4)
        {
            _a.ipv4.addr = a4;
            _a.ipv4.port = port;
        }
        else if (af == AddressFamily.ether)
        {
            _a.ether.addr = eth_a;
            _a.ether.port = port;
            _a.ether.scope_id = 0;
        }
        else
        {
            _a.ipv6.addr = a6;
            _a.ipv6.port = port;
            _a.ipv6.flow_info = 0;
            _a.ipv6.scope_id = scope_id;
        }
        return taken;
    }

    version (Windows)
    {
        auto __debugOverview()
        {
            import urt.mem;
            char[] buffer = debug_alloc!char(112);
            ptrdiff_t len = toString(buffer, null, null);
            return buffer[0 .. len];
        }
    }

private:

    static ptrdiff_t parse_mac(const(char)[] s, ref ubyte[6] mac) pure
    {
        import urt.conv : get_digit;
        import urt.string.ascii : is_hex;

        size_t o = 0;
        foreach (i; 0 .. 6)
        {
            if (i > 0)
            {
                if (o >= s.length || s[o] != ':')
                    return -1;
                ++o;
            }
            if (o + 2 > s.length)
                return -1;
            if (o + 2 < s.length && s[o + 2].is_hex)
                return -1;      // 3+ digit group; not a mac
            uint hi = get_digit(s[o]);
            uint lo = get_digit(s[o + 1]);
            if (hi >= 16 || lo >= 16)
                return -1;
            mac[i] = cast(ubyte)(hi << 4 | lo);
            o += 2;
        }
        return o;
    }
}


unittest
{
    char[64] tmp;

    assert(~IPAddr(255, 255, 248, 0) == IPAddr(0, 0, 7, 255));
    assert((IPAddr(255, 255, 248, 0) & IPAddr(255, 0, 255, 255)) == IPAddr(255, 0, 248, 0));
    assert((IPAddr(255, 255, 248, 0) | IPAddr(255, 0, 255, 255)) == IPAddr(255, 255, 255, 255));
    assert((IPAddr(255, 255, 248, 0) ^ IPAddr(255, 0, 255, 255)) == IPAddr(0, 255, 7, 255));
    assert(IPNetworkAddress(IPAddr(), 21).net_mask() == IPAddr(0xFF, 0xFF, 0xF8, 0));
    assert(IPNetworkAddress(IPAddr(192, 168, 0, 10), 24).get_network() == IPAddr(192, 168, 0, 0));
    assert(IPNetworkAddress(IPAddr(192, 168, 0, 10), 24).get_local() == IPAddr(0, 0, 0, 10));

    assert(tmp[0 .. IPAddr(192, 168, 0, 1).toString(tmp, null, null)] == "192.168.0.1");
    assert(tmp[0 .. IPAddr(0, 0, 0, 0).toString(tmp, null, null)] == "0.0.0.0");

    IPAddr addr;
    assert(addr.fromString("192.168.0.1/24") == 11 && addr == IPAddr(192, 168, 0, 1));
    assert(addr.fromString("0.0.0.0:21") == 7 && addr == IPAddr(0, 0, 0, 0));
    addr |= IPAddr(1, 2, 3, 4);
    assert(addr == IPAddr(1, 2, 3, 4));

    assert(tmp[0 .. IPNetworkAddress(IPAddr(192, 168, 0, 0), 24).toString(tmp, null, null)] == "192.168.0.0/24");
    assert(tmp[0 .. IPNetworkAddress(IPAddr(0, 0, 0, 0), 0).toString(tmp, null, null)] == "0.0.0.0/0");

    IPNetworkAddress subnet;
    assert(subnet.fromString("192.168.0.0/24") == 14 && subnet == IPNetworkAddress(IPAddr(192, 168, 0, 0), 24));
    assert(subnet.fromString("0.0.0.0/0") == 9 && subnet == IPNetworkAddress(IPAddr(0, 0, 0, 0), 0));
    foreach (text; [ "x", "192.168.0", "192.168.0.0", "192.168.0.0/", "192.168.0.0/33" ])
        assert(subnet.fromString(text) == -1);
    assert(subnet.fromString("1.2.3.4") == -1);
    assert(subnet.fromString("1.2.3.4/33") == -1);
    assert(subnet.fromString("1.2.3.4/a") == -1);

    assert(~IPv6Addr(0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFF0, 0, 0, 0) == IPv6Addr(0, 0, 0, 0, 0xF, 0xFFFF, 0xFFFF, 0xFFFF));
    assert((IPv6Addr(0xFFFF, 0, 1, 2, 3, 4, 5, 6) & IPv6Addr(0xFF00, 0, 3, 0, 0, 0, 0, 2)) == IPv6Addr(0xFF00, 0, 1, 0, 0, 0, 0, 2));
    assert((IPv6Addr(0xFFFF, 0, 1, 2, 3, 4, 5, 6) | IPv6Addr(0xFF00, 0, 3, 0, 0, 0, 0, 2)) == IPv6Addr(0xFFFF, 0, 3, 2, 3, 4, 5, 6));
    assert((IPv6Addr(0xFFFF, 0, 1, 2, 3, 4, 5, 6) ^ IPv6Addr(0xFF00, 0, 3, 0, 0, 0, 0, 2)) == IPv6Addr(0xFF, 0, 2, 2, 3, 4, 5, 4));
    assert(IPv6NetworkAddress(IPv6Addr(), 21).net_mask() == IPv6Addr(0xFFFF, 0xF800, 0, 0, 0, 0, 0, 0));
    assert(IPv6NetworkAddress(IPv6Addr.loopback, 64).get_network() == IPv6Addr.any);
    assert(IPv6NetworkAddress(IPv6Addr(0x2001, 0xdb8, 0, 1, 0, 0, 0, 1), 32).get_network() == IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 0));
    assert(IPv6NetworkAddress(IPv6Addr(0x2001, 0xdb8, 0, 1, 0, 0, 0, 1), 32).get_local() == IPv6Addr(0, 0, 0, 1, 0, 0, 0, 1));

    assert(tmp[0 .. IPv6Addr(0x2001, 0xdb8, 0, 1, 0, 0, 0, 1).toString(tmp, null, null)] == "2001:db8:0:1::1");
    assert(tmp[0 .. IPv6Addr(0x2001, 0xdb8, 0, 0, 1, 0, 0, 1).toString(tmp, null, null)] == "2001:db8::1:0:0:1");
    assert(tmp[0 .. IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 0).toString(tmp, null, null)] == "2001:db8::");
    assert(tmp[0 .. IPv6Addr(0, 0, 0, 0, 0, 0, 0, 1).toString(tmp, null, null)] == "::1");
    assert(tmp[0 .. IPv6Addr(0, 0, 0, 0, 0, 0, 0, 0).toString(tmp, null, null)] == "::");

    IPv6Addr addr6;
    assert(addr6.fromString("::") == 2 && addr6.s[] == [0,0,0,0,0,0,0,0]);
    assert(addr6.fromString("1::") == 3 && addr6.s[] == [1,0,0,0,0,0,0,0]);
    assert(addr6.fromString("::2") == 3 && addr6.s[] == [0,0,0,0,0,0,0,2]);
    assert(addr6.fromString("1::2") == 4 && addr6.s[] == [1,0,0,0,0,0,0,2]);
    assert(addr6.fromString("1:FFFF::2") == 9 && addr6.s[] == [1,0xFFFF,0,0,0,0,0,2]);
    assert(addr6.fromString("1:2:3:4:5:6:7:8") == 15 && addr6.s[] == [1,2,3,4,5,6,7,8]);
    assert(addr6.fromString("1:2:3:4") == -1);
    assert(addr6.fromString("1:2:3:4:5:6:7:8:9") == -1);
    assert(addr6.fromString("1:2:3:4:5:6:7:8:") == -1);
    assert(addr6.fromString("10000::2") == -1);
    assert(addr6.fromString(":2") == -1);
    assert(addr6.fromString("2:") == -1);
    assert(addr6.fromString(":2:") == -1);
    assert(addr6.fromString(":2::") == -1);
    assert(addr6.fromString(":2::1") == -1);
    assert(addr6.fromString("::2:") == -1);
    assert(addr6.fromString("1::2:") == -1);
    assert(addr6.fromString("1:::2") == -1);
    assert(addr6.fromString("::G") == 2 && addr6 == IPv6Addr(0, 0, 0, 0, 0, 0, 0, 0));
    assert(addr6.fromString("1::2.3") == 4 && addr6 == IPv6Addr(1, 0, 0, 0, 0, 0, 0, 2));
    assert(addr6.fromString("1::2 4") == 4 && addr6 == IPv6Addr(1, 0, 0, 0, 0, 0, 0, 2));
    assert(addr6.fromString("2001:db8::1/24") == 11 && addr6 == IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1));


    assert(tmp[0 .. IPv6NetworkAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 24).toString(tmp, null, null)] == "2001:db8::1/24");
    assert(tmp[0 .. IPv6NetworkAddress(IPv6Addr(), 0).toString(tmp, null, null)] == "::/0");

    IPv6NetworkAddress subnet6;
    assert(subnet6.fromString("2001:db8::1/24") == 14 && subnet6 == IPv6NetworkAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 24));
    assert(subnet6.fromString("::/0") == 4 && subnet6 == IPv6NetworkAddress(IPv6Addr(), 0));
    foreach (text; [ "x", "2001:db8", "2001:db8::1", "2001:db8::1/" ])
        assert(subnet6.fromString(text) == -1);
    assert(subnet6.fromString("1::2") == -1);
    assert(subnet6.fromString("1::2/129") == -1);
    assert(subnet6.fromString("1::2/a") == -1);

    assert(tmp[0 .. InetAddress(IPAddr(192, 168, 0, 1), 12345).toString(tmp, null, null)] == "192.168.0.1:12345");
    assert(tmp[0 .. InetAddress(IPAddr(10, 0, 0, 0), 21).toString(tmp, null, null)] == "10.0.0.0:21");

    assert(tmp[0 .. InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 1, 0, 0, 0, 1), 12345).toString(tmp, null, null)] == "[2001:db8:0:1::1]:12345");
    assert(tmp[0 .. InetAddress(IPv6Addr(), 21).toString(tmp, null, null)] == "[::]:21");

    InetAddress address;
    assert(address.fromString("192.168.0.1:21") == 14 && address == InetAddress(IPAddr(192, 168, 0, 1), 21));
    assert(address.fromString("10.0.0.1:12345") == 14 && address == InetAddress(IPAddr(10, 0, 0, 1), 12345));

    assert(address.fromString("[2001:db8:0:1::1]:12345") == 23 && address == InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 1, 0, 0, 0, 1), 12345));
    assert(address.fromString("[::]:21") == 7 && address == InetAddress(IPv6Addr(), 21));
    assert(address.fromString("[::]:a") == -1);
    assert(address.fromString("[::]:65536") == -1);

    static immutable ubyte[6] test_mac = [0x02, 0x13, 0x37, 0xAA, 0xBB, 0x64];
    assert(tmp[0 .. InetAddress(test_mac, 1234).toString(tmp, null, null)] == "[02:13:37:AA:BB:64]:1234");
    assert(address.fromString("[02:13:37:aa:bb:64]:1234") == 24 && address == InetAddress(test_mac, 1234));
    assert(address.fromString("02:13:37:AA:BB:64") == 17 && address.family == AddressFamily.ether && address._a.ether.port == 0);
    assert(address.fromString("[02:13:37:aa:bb]:1234") == -1);
    assert(address.fromString("[02:13:37:aa:bb:641]:1234") == -1);
    assert(address.fromString("192.168.0") == -1 && address.family == AddressFamily.ether);
    assert(address.fromString("[aa:bb:cc:dd:ee:ff:11:22]:80") == 28 && address.family == AddressFamily.ipv6);

    assert(address.fromString("[02:13:37:aa:bb:64]:1234") == 24);
    assert(address.port == 1234 && !address.addr_any);
    address.port = 99;
    assert(address.port == 99 && address._a.ether.port == 99);
    InetAddress any_e = InetAddress(cast(ubyte[6])[0, 0, 0, 0, 0, 0], 7);
    assert(any_e.addr_any && any_e.port == 7);
    InetAddress same_a = InetAddress(test_mac, 1);
    InetAddress same_b = InetAddress(test_mac, 2);
    assert(same_a.same_addr(same_b) && !same_a.same_addr(any_e));
    assert(!same_a.same_addr(InetAddress(IPAddr(1, 2, 3, 4), 1)));
    assert(InetAddress(IPAddr.any, 80).addr_any && !InetAddress(IPAddr(10, 0, 0, 1), 80).addr_any);

    // IPAddr sorting tests
    {
        IPAddr[8] expected = [
            IPAddr(0, 0, 0, 0),
            IPAddr(1, 2, 3, 4),
            IPAddr(1, 2, 3, 5),
            IPAddr(1, 2, 4, 4),
            IPAddr(10, 0, 0, 1),
            IPAddr(127, 0, 0, 1),
            IPAddr(192, 168, 1, 1),
            IPAddr(255, 255, 255, 255),
        ];

        for (size_t i = 0; i < expected.length - 1; ++i)
        {
            assert(expected[i].opCmp(expected[i]) == 0, "IPAddr self-comparison failed");
            assert(expected[i].opCmp(expected[i+1]) < 0, "IPAddr sorting is incorrect");
            assert(expected[i+1].opCmp(expected[i]) > 0, "IPAddr sorting is incorrect");
        }
    }

    // IPv6Addr sorting tests
    {
        IPv6Addr[14] expected = [
            IPv6Addr(0, 0, 0, 0, 0, 0, 0, 0), // ::
            IPv6Addr(0, 0, 0, 0, 0, 0, 0, 1), // ::1
            IPv6Addr(0, 0, 0, 0, 0, 0, 0, 2), // ::2
            IPv6Addr(0, 0, 0, 0, 0, 0, 9, 0), // ::9:0
            IPv6Addr(0, 0, 0, 0, 0, 8, 0, 0), // ::8:0:0
            IPv6Addr(0, 0, 0, 0, 7, 0, 0, 0), // ::7:0:0:0
            IPv6Addr(0, 0, 0, 6, 0, 0, 0, 0), // 0:0:0:6::
            IPv6Addr(0, 0, 5, 0, 0, 0, 0, 0), // 0:0:5::
            IPv6Addr(0, 4, 0, 0, 0, 0, 0, 0), // 0:4::
            IPv6Addr(1, 0, 0, 0, 0, 0, 0, 0), // 1::
            IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1),
            IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 2),
            IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1),
            IPv6Addr(0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff),
        ];

        for (size_t i = 0; i < expected.length - 1; ++i)
        {
            assert(expected[i].opCmp(expected[i]) == 0, "IPv6Addr self-comparison failed");
            assert(expected[i].opCmp(expected[i+1]) < 0, "IPv6Addr sorting is incorrect");
            assert(expected[i+1].opCmp(expected[i]) > 0, "IPv6Addr sorting is incorrect");
        }
    }

    // InetAddress sorting tests
    {
        InetAddress[10] expected = [
            // ipv4 sorted first
            InetAddress(IPAddr(10, 0, 0, 1), 80),
            InetAddress(IPAddr(127, 0, 0, 1), 8080),
            InetAddress(IPAddr(192, 168, 1, 1), 80),
            InetAddress(IPAddr(192, 168, 1, 1), 443),

            // ipv6 sorted next
            InetAddress(IPv6Addr(1, 0, 0, 0, 0, 0, 0, 0), 1024),
            InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 80, 0, 0),
            InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 433, 1, 1),
            InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 8080, 0, 0), // flow=0, scope=0
            InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 8080, 0, 1), // flow=0, scope=1
            InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 8080, 1, 0), // flow=1, scope=0
        ];

        for (size_t i = 0; i < expected.length - 1; ++i)
        {
            assert(expected[i].opCmp(expected[i]) == 0, "InetAddress self-comparison failed");
            assert(expected[i].opCmp(expected[i+1]) < 0, "InetAddress sorting is incorrect");
            assert(expected[i+1].opCmp(expected[i]) > 0, "InetAddress sorting is incorrect");
        }
    }

    static struct TestScopes
    {
    nothrow @nogc:
        static bool to_native(AddressFamily, uint scope_id, out uint native)
        {
            if (scope_id != 7 && scope_id != 8)
                return false;
            native = scope_id - 4;
            return true;
        }
        static uint from_native(AddressFamily, uint native)
            => native == 3 || native == 4 ? native + 4 : 0x8000_0000 | native;
        static const(char)[] name(uint scope_id, char[] buffer)
            => scope_id == 7 ? "eth0" : null;
        static uint parse(const(char)[] zone)
            => zone[] == "eth0" || zone[] == "18446744073709551617eth0" ? 7 : 0;
    }
    static immutable InetScopeProvider test_provider = InetScopeProvider(&TestScopes.to_native, &TestScopes.from_native, &TestScopes.name, &TestScopes.parse);

    char[64] buf;
    InetAddress a;
    uint native;

    assert(a.fromString("[fe80::1%3]:80") == 14 && a._a.ipv6.scope_id == 3 && a.port == 80);
    assert(buf[0 .. a.toString(buf, null, null)] == "[fe80::1%3]:80");
    assert(a.fromString("[fe80::1%eth0]:80") == -1);
    assert(inet_scope_to_native(AddressFamily.ipv6, 3, native) && native == 3);

    foreach (zone; ["1", "0000000000000000000000000000000000000001"])
    {
        uint scope_id;
        assert(inet_scope_parse(zone, scope_id) == zone.length && scope_id == 1);
    }
    foreach (zone; ["2147483647", "0002147483647"])
    {
        uint scope_id;
        assert(inet_scope_parse(zone, scope_id) == zone.length && scope_id == int.max);
    }
    foreach (zone; ["0", "000", "-1", "-2147483648", "2147483648", "4294967295", "18446744073709551615", "18446744073709551616", "18446744073709551617", "999999999999999999999999999999999999999"])
    {
        uint scope_id;
        assert(inet_scope_parse(zone, scope_id) == -1);
    }
    assert(a.fromString("[fe80::1%18446744073709551617]:80") == -1);

    InetAddress link = InetAddress.link(3, 4827);
    InetAddress link_low = InetAddress.link(3, 4826);
    assert(link.family == AddressFamily.link && link.port == 4827 && !link.addr_any);
    assert(buf[0 .. link.toString(buf, null, null)] == "%3:4827");
    assert(link != link_low && link.same_addr(link_low) && link_low < link && link.toHash != link_low.toHash);
    assert(InetAddress.link(0, 1).addr_any);

    register_inet_scope_provider(&test_provider);
    assert(a.fromString("fe80::1%18446744073709551617") == -1);
    assert(a.fromString("fe80::1%18446744073709551617eth0") == "fe80::1%18446744073709551617eth0".length && a._a.ipv6.scope_id == 7);
    assert(a.fromString("fe80::1%eth0") == 12 && a._a.ipv6.scope_id == 7 && a.port == 0);
    assert(buf[0 .. a.toString(buf, null, null)] == "[fe80::1%eth0]:0");
    assert(a.fromString("[fe80::1%3]:5") == 13 && a._a.ipv6.scope_id == 7 && a.port == 5);
    assert(a.fromString("fe80::1%9") == 9 && a._a.ipv6.scope_id == (0x8000_0000 | 9));
    assert(a.fromString("fe80::1%wlan") == -1);
    assert(a.fromString("fe80::1%2147483648") == -1);
    a._a.ipv6.scope_id = 8;
    assert(buf[0 .. a.toString(buf, null, null)] == "[fe80::1%4]:0");
    assert(a.fromString("fe80::1%4") == 9 && a._a.ipv6.scope_id == 8);
    a._a.ipv6.scope_id = 9;
    assert(a.toString(buf, null, null) == -1);
    assert(a.fromString("fe80::1%") == -1);
    assert(a.fromString("[fe80::1%eth0:80") == -1);
    assert(inet_scope_to_native(AddressFamily.ipv6, 0, native) && native == 0);
    assert(inet_scope_to_native(AddressFamily.ipv6, 7, native) && native == 3);
    assert(!inet_scope_to_native(AddressFamily.ipv6, 5, native));
    assert(inet_scope_from_native(AddressFamily.ipv6, 0) == 0);
    assert(inet_scope_from_native(AddressFamily.ipv6, 3) == 7);
    register_inet_scope_provider(null);

    InetAddress b = InetAddress(IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1), 80, 0, 1);
    InetAddress c = InetAddress(IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1), 80, 0, 2);
    assert(b != c && b.same_addr(c) && b.opCmp(c) < 0 && c.opCmp(b) > 0);
    c._a.ipv6.scope_id = 0x8000_0001;
    assert(b.opCmp(c) < 0 && c.opCmp(b) > 0);

    assert(IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1).is_link_scoped);
    assert(IPv6Addr(0xff02, 0, 0, 0, 0, 0, 0, 1).is_link_scoped);
    assert(IPv6Addr(0xff01, 0, 0, 0, 0, 0, 0, 1).is_link_scoped);
    assert(!IPv6Addr(0xff05, 0, 0, 0, 0, 0, 0, 1).is_link_scoped);
    assert(!IPv6Addr(0xff0e, 0, 0, 0, 0, 0, 0, 1).is_link_scoped);
    assert(!IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1).is_link_scoped);
}


private:

__gshared const(InetScopeProvider)* _scope_provider;
