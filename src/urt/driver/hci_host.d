/// A small Bluetooth LE host for controllers that speak HCI.
///
/// Scans, advertises, connects and acts as a GATT client. It does not pair, and it offers no
/// attributes of its own. The transport passes received bytes to `host_receive`, and everything,
/// callbacks included, runs in the caller's context. A callback may close the host.
module urt.driver.hci_host;

import urt.driver.ble;
import urt.log : log_error, log_warning;
import urt.mem.alloc : alloc, free;
import urt.time : get_time, MonoTime, msecs, seconds;
import urt.uuid : GUID;

nothrow @nogc:
package:

/// Sends one complete packet, starting with its type. Returns false if it does not fit yet.
alias HciSend = bool function(const(ubyte)[] packet) nothrow @nogc;
alias HciVendorEvent = void function(const(ubyte)[] parameters) nothrow @nogc;
alias HciForget = void function(ushort handle) nothrow @nogc;
alias HciWake = void function() nothrow @nogc;

enum HciPacket : ubyte
{
    command = 1,
    acl = 2,
    event = 4,
}

struct HostCallbacks
{
    BLEScanCallback scan;
    BLEConnCallback conn;
    BLEDiscoverCallback discover;
    BLEReadCallback read;
    BLEWriteCallback write;
    BLENotifyCallback notify;
}

__gshared HostCallbacks host_callbacks;

/// Common HCI operations. A starting radio can queue a scan or an
/// advertisement. Connections and GATT require the controller to be up.
/// Each transport owns its lifecycle, wake callback and receive queue.
mixin template HciDriver(alias radio_open, alias controller_up)
{
public nothrow @nogc:

    bool ble_hw_scan_start(uint port, ref const BLEScanConfig cfg)
    {
        if (radio_open)
            host_scan_start(cfg);
        return radio_open;
    }

    void ble_hw_scan_stop(uint port)
    {
        host_scan_stop();
    }

    BLEAdv ble_hw_adv_start(uint port, ref const BLEAdvConfig cfg)
    {
        return radio_open && host_adv_start(cfg) ? BLEAdv(0) : BLEAdv.init;
    }

    void ble_hw_adv_stop(uint port, BLEAdv)
    {
        host_adv_stop();
    }

    bool ble_hw_connect(uint port, ref const ubyte[6] peer, BLEAddrType type, ref const BLEConnConfig cfg)
        => controller_up && host_connect(peer, type, cfg);
    void ble_hw_connect_cancel(uint port)
    {
        if (controller_up)
            host_connect_cancel();
    }
    bool ble_hw_disconnect(uint port, BLEConn conn)
        => controller_up && host_disconnect(conn);
    bool ble_hw_gatt_discover(uint port, BLEConn conn)
        => controller_up && host_discover(conn);
    bool ble_hw_gatt_read(uint port, BLEConn conn, ushort handle)
        => controller_up && host_read(conn, handle);
    bool ble_hw_gatt_write(uint port, BLEConn conn, ushort handle, const(ubyte)[] data, bool with_response)
        => controller_up && host_write(conn, handle, data, with_response);
    bool ble_hw_gatt_subscribe(uint port, BLEConn conn, ushort handle, bool enable)
        => controller_up && host_subscribe(conn, handle, enable);
    ushort ble_hw_get_mtu(uint port, BLEConn conn)
        => controller_up ? host_mtu(conn) : 0;
    byte ble_hw_get_rssi(uint port, BLEConn conn)
        => controller_up ? host_rssi(conn) : -128;

    bool ble_hw_get_mac(uint port, ref ubyte[6] mac)
    {
        if (!controller_up || !host_ready)
            return false;
        mac = host_address;
        return true;
    }

    void ble_hw_set_scan_callback(uint port, BLEScanCallback cb)
    {
        host_callbacks.scan = cb;
    }

    void ble_hw_set_conn_callback(uint port, BLEConnCallback cb)
    {
        host_callbacks.conn = cb;
    }

    void ble_hw_set_discover_callback(uint port, BLEDiscoverCallback cb)
    {
        host_callbacks.discover = cb;
    }

    void ble_hw_set_read_callback(uint port, BLEReadCallback cb)
    {
        host_callbacks.read = cb;
    }

    void ble_hw_set_write_callback(uint port, BLEWriteCallback cb)
    {
        host_callbacks.write = cb;
    }

    void ble_hw_set_notify_callback(uint port, BLENotifyCallback cb)
    {
        host_callbacks.notify = cb;
    }
}

/// Collects packets from a byte stream.
struct HciReader
{
nothrow @nogc:

    /// Returns true when `packet` is complete, until the next call. Starts a packet at a known type
    /// byte and skips one that is too long to keep.
    bool put(ubyte value)
    {
        if (_done)
            _used = _done = 0;
        if (_used == 0 && value != HciPacket.event && value != HciPacket.acl)
            return false;
        if (_used < _data.length)
            _data[_used] = value;
        ++_used;
        const header = _data[0] == HciPacket.event ? 3 : 5;
        if (_used < header)
            return false;
        const length = header + (_data[0] == HciPacket.event ? _data[2] : _data[3] | _data[4] << 8);
        if (_used < length)
            return false;
        if (length > _data.length)
        {
            _used = 0;
            return false;
        }
        _done = 1;
        return true;
    }

    const(ubyte)[] packet() const return
        => _data[0 .. _used];

    void clear()
    {
        _used = _done = 0;
    }

private:
    ubyte[264] _data;
    uint _used;
    ubyte _done;
}

/// Whether a packet, starting with its type, carries data for a connection.
bool is_acl_for(const(ubyte)[] packet, ushort handle)
    => packet.length >= 3 && packet[0] == HciPacket.acl && (get16(packet[1 .. 3]) & 0xfff) == handle;

/// Starts the host on a controller that has just been reset. `vendor` gets the events only its driver understands.
/// A driver that queues what it sends drops the data of a connection in `forget`, as its handle may be used again.
/// `wake` is called when `host_deadline` has become earlier.
void host_start(HciSend send, HciVendorEvent vendor = null, HciForget forget = null, HciWake wake = null)
{
    _send = send;
    _forget = forget;
    _wake = wake;
    _due = MonoTime.init;
    _vendor = vendor;
    _credits = 1;
    _address[] = 0;
    _acl_size = 0;
    _acl_credits = 0;
    _state = State.starting;
    _setup = Op.set_event_mask;
    static immutable ubyte[8] events = [0xff, 0xff, 0xff, 0xff, 0xff, 0x1f, 0, 0x20]; // the default, and LE
    command(Op.set_event_mask, events);
    pump();
}

/// Forgets every connection and request without telling the controller or the callbacks.
void host_stop()
{
    ++_generation;
    foreach (ref c; _conns)
        release(c);
    while (_acl_used)
        free(pop_acl().data);
    _commands_used = 0;
    _advertising = _want_advertising = false;
    _scanning = _want_scan = _scan_pending = _want_connect = false;
    _attempt = Attempt.none;
    _state = State.stopped;
    _reader.clear();
    _drops = 0;
    host_callbacks = HostCallbacks.init;
}

bool host_ready()
    => _state == State.ready;

/// The controller refused to start or stopped answering. Only host_stop and a reset recover it.
bool host_failed()
    => _state == State.failed;

bool host_has_links()
{
    foreach (ref c; _conns)
        if (c.active)
            return true;
    return false;
}

/// Handles received bytes until one packet is complete. Returns the number used.
size_t host_receive(const(ubyte)[] bytes)
{
    foreach (i, b; bytes)
        if (_reader.put(b))
        {
            packet(_reader.packet);
            pump();
            return i + 1;
        }
    return bytes.length;
}

/// Applies timeouts and sends what is waiting. Call it after receiving, and by `host_deadline`.
void host_service()
{
    const now = get_time();
    if (_state != State.failed && _state != State.stopped && !_credits && now - _command_at > 4.seconds)
    {
        log_error("ble", "controller stopped answering");
        _state = State.failed;
    }
    if (_state != State.ready)
        return pump();
    foreach (ref c; _conns)
    {
        if (!c.active)
            continue;
        if (c.leaving && now - c.sent_at > 40.seconds) // longer than any supervision timeout
        {
            log_error("ble", "controller did not close a link");
            _state = State.failed;
        }
        else if (!c.closing && c.ops_used && c.sent && now - c.sent_at > 30.seconds)
        {
            // The peer has broken the attribute protocol, which allows nothing more on this link.
            c.sent = false;
            log_warning("ble", "peer stopped answering");
            c.closing = true;
        }
    }
    pump();
}

/// When the next timeout is due, or MonoTime.init if there is none.
MonoTime host_deadline()
{
    MonoTime next;
    if (_state == State.failed || _state == State.stopped)
        return next;
    if (!_credits)
        next = _command_at + 4.seconds;
    if (_state == State.ready)
        foreach (ref c; _conns)
        {
            if (!c.active || (!c.leaving && (c.closing || !c.ops_used || !c.sent)))
                continue;
            const due = c.sent_at + (c.leaving ? 40.seconds : 30.seconds);
            if (!next || due < next)
                next = due;
        }
    if (_retry_at && (!next || _retry_at < next))
        next = _retry_at;
    return next;
}

uint host_take_rx_drops()
{
    const n = _drops;
    _drops = 0;
    return n;
}

ref const(ubyte[6]) host_address()
    => _address;

void host_scan_start(ref const BLEScanConfig cfg)
{
    _scan = cfg;
    _want_scan = true;
    pump();
}

void host_scan_stop()
{
    _want_scan = false;
    pump();
}

/// Holds scanning to at most this window and interval while something else needs the air. Zero lifts the limit.
void host_scan_limit(ushort interval_ms, ushort window_ms)
{
    if (interval_ms == _limit_interval && window_ms == _limit_window)
        return;
    _limit_interval = interval_ms;
    _limit_window = window_ms;
    _scan_changed = _scanning;
    pump();
}

bool host_adv_start(ref const BLEAdvConfig cfg)
{
    if (!can_advertise(cfg.adv_type, conns_max) || cfg.adv_data.length > 31 || cfg.scan_rsp.length > 31)
        return false;
    _adv_type = cfg.adv_type;
    _adv_interval = units(cfg.interval_ms < 20 ? 20 : cfg.interval_ms, 625);
    _adv_data[0] = cast(ubyte)cfg.adv_data.length;
    _adv_data[1 .. 32] = 0;
    _adv_data[1 .. 1 + cfg.adv_data.length] = cfg.adv_data[];
    _adv_response[0] = cast(ubyte)cfg.scan_rsp.length;
    _adv_response[1 .. 32] = 0;
    _adv_response[1 .. 1 + cfg.scan_rsp.length] = cfg.scan_rsp[];
    _want_advertising = true;
    _adv_changed = true;
    pump();
    return true;
}

void host_adv_stop()
{
    _want_advertising = false;
    pump();
}

bool host_connect(ref const ubyte[6] peer, BLEAddrType type, ref const BLEConnConfig cfg)
{
    if (_state != State.ready || _want_connect || _attempt == Attempt.running || !vacant())
        return false;
    foreach (ref c; _conns)
        if (c.active && c.central && !c.announced && !c.cancelled)
            return false;
    _want_connect = true;
    _attempts = 0;
    alias p = _connection;
    p = 0;
    put16(p[0 .. 2], 0x10);
    put16(p[2 .. 4], 0x10);
    p[5] = type & 1;
    foreach (i; 0 .. 6)
        p[6 + i] = peer[5 - i];
    put16(p[13 .. 15], units(cfg.interval_min_ms, 1250));
    put16(p[15 .. 17], units(cfg.interval_max_ms, 1250));
    put16(p[17 .. 19], cfg.latency);
    put16(p[19 .. 21], cast(ushort)(cfg.timeout_ms / 10));
    // Each event may fill its interval. Counted in 625 us.
    put16(p[21 .. 23], units(cfg.interval_min_ms, 1250) * 2 - 2);
    put16(p[23 .. 25], units(cfg.interval_max_ms, 1250) * 2 - 2);
    pump();
    return true;
}

/// The attempt is not reported any more. Another may be requested at once, and starts when the controller is done
/// with this one.
void host_connect_cancel()
{
    _want_connect = false;
    if (_attempt == Attempt.running)
        _attempt = Attempt.cancelled;
    foreach (ref c; _conns)
        if (c.active && c.central && !c.announced)
            c.closing = c.cancelled = true;
    pump();
}

bool host_disconnect(BLEConn conn)
{
    auto c = find(conn);
    if (!c)
        return false;
    c.closing = true;
    pump();
    return true;
}

bool host_discover(BLEConn conn)
{
    auto c = find(conn);
    if (!c || c.discovering || !request(*c, Kind.services))
        return false;
    if (!c.table)
        c.table = cast(Table*)allocate(Table.sizeof).ptr;
    if (!c.table)
    {
        --c.ops_used;
        return false;
    }
    c.table.num_services = c.table.num_chars = 0;
    c.table.overflow = false;
    c.discovering = true;
    c.cursor = 1;
    pump();
    return true;
}

bool host_read(BLEConn conn, ushort handle)
{
    auto c = find(conn);
    if (!c || !request(*c, Kind.read, handle))
        return false;
    pump();
    return true;
}

bool host_write(BLEConn conn, ushort handle, const(ubyte)[] data, bool with_response)
{
    auto c = find(conn);
    if (!c || data.length > c.mtu - 3)
        return false;
    bool sent;
    if (with_response)
        sent = request(*c, Kind.write, handle, data);
    else
    {
        ubyte[mtu_max] p = void;
        p[0] = Att.write_cmd;
        put16(p[1 .. 3], handle);
        p[3 .. 3 + data.length] = data[];
        sent = send_l2cap(*c, Channel.att, p[0 .. 3 + data.length]);
    }
    pump();
    return sent;
}

bool host_subscribe(BLEConn conn, ushort handle, bool enable)
{
    auto c = find(conn);
    if (!c)
        return false;
    foreach (ref n; c.notifiers)
        if (n.handle == handle)
        {
            ubyte[2] value = [enable ? (n.indicate ? 2 : 1) : 0, 0];
            const queued = request(*c, Kind.subscribe, n.cccd_handle, value);
            pump();
            return queued;
        }
    return false;
}

ushort host_mtu(BLEConn conn)
{
    auto c = find(conn);
    return c ? c.mtu : 0;
}

/// The last known value, and a request for a fresh one.
byte host_rssi(BLEConn conn)
{
    auto c = find(conn);
    if (!c)
        return -128;
    ubyte[2] p;
    put16(p, c.handle);
    command(Op.read_rssi, p);
    pump();
    return c.rssi;
}


private:

enum ushort mtu_max = 247;
enum uint attempts_max = 5, commands_max = 12, acl_max = 24, ops_max = 9, services_max = 32, chars_max = 64;

// The BK7231N's controller can only scan. It cannot start a connection, and it stops scanning when it advertises.
version (unittest)
    enum uint conns_max = 4;
else version (BK7231N)
    enum uint conns_max = 0;
else
    enum uint conns_max = 4;

// Directed advertising names its peer, which the configuration cannot.
bool can_advertise(BLEAdvType type, uint conns) pure
    => conns && type != BLEAdvType.connectable_direct;

enum State : ubyte { stopped, starting, ready, failed }

enum Op : ushort
{
    disconnect = 0x0406,
    set_event_mask = 0x0c01,
    read_buffer_size = 0x1005,
    read_address = 0x1009,
    read_rssi = 0x1405,
    le_set_event_mask = 0x2001,
    le_read_buffer_size = 0x2002,
    le_adv_parameters = 0x2006,
    le_adv_data = 0x2008,
    le_scan_response = 0x2009,
    le_adv_enable = 0x200a,
    le_scan_parameters = 0x200b,
    le_scan_enable = 0x200c,
    le_create_connection = 0x200d,
    le_cancel_connection = 0x200e,
    le_update_connection = 0x2013,
    le_refuse_key = 0x201b,
}

enum Channel : ushort { att = 4, signalling = 5, security = 6 }

enum Att : ubyte
{
    error = 0x01,
    mtu_req = 0x02,
    mtu_rsp = 0x03,
    find_info_req = 0x04,
    find_info_rsp = 0x05,
    find_type_req = 0x06,
    read_type_req = 0x08,
    read_type_rsp = 0x09,
    read_req = 0x0a,
    read_rsp = 0x0b,
    read_group_req = 0x10,
    read_group_rsp = 0x11,
    write_req = 0x12,
    write_rsp = 0x13,
    notification = 0x1b,
    indication = 0x1d,
    confirmation = 0x1e,
    write_cmd = 0x52,
}

enum Kind : ubyte { mtu, services, chars, descriptors, read, write, subscribe }

struct Command
{
    ushort op;
    ubyte length;
    ubyte[32] data;
}

struct AclFrame
{
    ubyte[] data;
    ushort handle;
    ubyte id;
}

struct Request
{
    Kind kind;
    ushort handle;
    ubyte[] data;
}

struct Service
{
    ushort first, last;
    GUID uuid;
}

struct Table
{
    uint num_services, num_chars, current;
    bool overflow;
    Service[services_max] services;
    BLEGattChar[chars_max] chars;
}

/// A characteristic that can notify, kept from discovery for host_subscribe.
struct Notifier
{
    ushort handle, cccd_handle;
    bool indicate;
}

// The connection attempt the controller is making.
enum Attempt : ubyte
{
    none,
    running,
    cancelled,  // the application gave up on it
    cancelling, // the controller has been asked to stop
}

struct Conn
{
    bool active;      // the controller has this link
    bool announced;   // the application knows about it
    bool cancelled;   // the application gave up on it before it was announced
    bool closing;     // to be disconnected
    bool leaving;     // the controller has been asked to disconnect it
    bool central;
    bool discovering;
    bool sent;        // the first request awaits its response
    ubyte id;
    byte rssi;
    ushort handle;
    ushort mtu;
    ushort cursor;    // next attribute to discover
    ushort in_flight; // fragments the controller holds
    MonoTime sent_at;
    Request[ops_max] ops;
    uint ops_first, ops_used;
    Table* table;     // only during discovery
    Notifier[] notifiers;
    ubyte[mtu_max + 4] rx;
    uint rx_used;
}

__gshared HciSend _send;
__gshared HciVendorEvent _vendor;
__gshared HciForget _forget;
__gshared HciWake _wake;
__gshared MonoTime _command_at;
__gshared MonoTime _retry_at;   // while there was no memory for a packet
__gshared MonoTime _due;        // the deadline the driver knows
__gshared State _state;
__gshared Op _setup;
__gshared HciReader _reader;
__gshared uint _generation, _drops;
__gshared ubyte[6] _address;
__gshared Command[commands_max] _commands;
__gshared uint _commands_first, _commands_used, _credits;
__gshared AclFrame[acl_max] _acl;
__gshared uint _acl_first, _acl_used, _acl_credits, _acl_size;
__gshared Conn[conns_max] _conns;
__gshared ubyte _next_id;
__gshared BLEScanConfig _scan;
__gshared bool _want_scan, _scanning, _scan_pending;
__gshared bool _want_advertising, _advertising, _adv_changed;
__gshared BLEAdvType _adv_type;
__gshared ushort _adv_interval, _limit_interval, _limit_window;
__gshared bool _scan_changed;
__gshared ubyte[32] _adv_data, _adv_response;
__gshared bool _want_connect;
__gshared Attempt _attempt;
__gshared ubyte _attempts;
__gshared ubyte[25] _connection; // the parameters of the latest request

void[] allocate(size_t size)
{
    version (unittest)
        if (out_of_memory)
            return null;
    return alloc(size, 4);
}

ushort get16(const(ubyte)[] p)
    => cast(ushort)(p[0] | p[1] << 8);

void put16(ubyte[] p, uint value)
{
    p[0] = cast(ubyte)value;
    p[1] = cast(ubyte)(value >> 8);
}

ushort units(uint ms, uint us)
{
    const n = (ms * 1000 + us - 1) / us;
    return cast(ushort)(n > 0x4000 ? 0x4000 : n);
}

Conn* vacant()
{
    foreach (ref c; _conns)
        if (!c.active)
            return &c;
    return null;
}

Conn* find(BLEConn conn)
{
    foreach (ref c; _conns)
        if (c.active && c.announced && c.id == conn.id)
            return &c;
    return null;
}

Conn* find_handle(ushort handle)
{
    foreach (ref c; _conns)
        if (c.active && c.handle == handle)
            return &c;
    return null;
}

ubyte new_id()
{
    for (;;)
    {
        const id = _next_id++;
        bool used = id == ubyte.max;
        foreach (ref c; _conns)
            used |= c.active && c.id == id;
        if (!used)
            return id;
    }
}

void release(ref Conn c)
{
    // The controller can immediately reuse a disconnected handle.
    if (c.active && _forget)
        _forget(c.handle);
    if (c.active)
        for (auto left = _acl_used; left; --left)
        {
            auto f = pop_acl();
            if (f.id == c.id)
                free(f.data);
            else
                _acl[(_acl_first + _acl_used++) % acl_max] = f;
        }
    while (c.ops_used)
        free(pop_request(c).data);
    if (c.table)
        free((cast(void*)c.table)[0 .. Table.sizeof]);
    free(c.notifiers);
    c = Conn.init;
}

bool command(Op op, const(ubyte)[] data = null)
{
    if (_commands_used == commands_max)
    {
        log_error("ble", "command queue full, dropped ", cast(uint)op);
        return false;
    }
    auto c = &_commands[(_commands_first + _commands_used++) % commands_max];
    c.op = op;
    c.length = cast(ubyte)data.length;
    c.data[0 .. data.length] = data[];
    return true;
}

AclFrame pop_acl()
{
    auto f = _acl[_acl_first];
    _acl_first = (_acl_first + 1) % acl_max;
    --_acl_used;
    return f;
}

bool send_l2cap(ref Conn c, Channel channel, const(ubyte)[] payload)
{
    if (!_acl_size)
        return false;
    const total = payload.length + 4;
    const fragments = (total + _acl_size - 1) / _acl_size;
    if (_acl_used + fragments > acl_max)
        return false;
    ubyte[mtu_max + 4] p = void;
    put16(p[0 .. 2], cast(uint)payload.length);
    put16(p[2 .. 4], channel);
    p[4 .. total] = payload[];
    const kept = _acl_used;
    for (size_t at; at < total; at += _acl_size)
    {
        const n = total - at < _acl_size ? total - at : _acl_size;
        auto f = cast(ubyte[])allocate(n + 5);
        if (!f.ptr)
        {
            _retry_at = get_time() + 100.msecs;
            while (_acl_used > kept)
                free(_acl[(_acl_first + --_acl_used) % acl_max].data);
            return false;
        }
        f[0] = HciPacket.acl;
        put16(f[1 .. 3], c.handle | (at ? 0x1000 : 0));
        put16(f[3 .. 5], cast(uint)n);
        f[5 .. $] = p[at .. at + n];
        _acl[(_acl_first + _acl_used++) % acl_max] = AclFrame(f, c.handle, c.id);
    }
    return true;
}

void pump()
{
    _retry_at = MonoTime.init;
    send_waiting();
    const due = host_deadline();
    if (_wake && due && (!_due || due < _due))
        _wake();
    _due = due;
}

void send_waiting()
{
    if (_state == State.stopped || _state == State.failed)
        return;
    if (_state == State.ready)
        reconcile();
    while (_credits && _commands_used)
    {
        const c = &_commands[_commands_first];
        ubyte[36] p = void;
        p[0] = HciPacket.command;
        put16(p[1 .. 3], c.op);
        p[3] = c.length;
        p[4 .. 4 + c.length] = c.data[0 .. c.length];
        if (!_send(p[0 .. 4 + c.length]))
            return;
        _commands_first = (_commands_first + 1) % commands_max;
        --_commands_used;
        --_credits;
        _command_at = get_time();
    }
    foreach (ref c; _conns)
        if (c.active && !c.closing && c.ops_used && !c.sent && transmit(c, c.ops[c.ops_first]))
        {
            c.sent = true;
            c.sent_at = get_time();
        }
    while (_acl_credits && _acl_used)
    {
        auto f = _acl[_acl_first];
        auto c = find_handle(f.handle);
        if (c && (c.id != f.id || c.closing))
            c = null;
        if (c && !_send(f.data))
            return;
        pop_acl();
        free(f.data);
        if (c)
        {
            ++c.in_flight;
            --_acl_credits;
        }
    }
}

// Brings the links, scanner and advertiser to the state the application asked for.
void reconcile()
{
    if (_attempt == Attempt.cancelled && _commands_used < commands_max && command(Op.le_cancel_connection))
        _attempt = Attempt.cancelling;
    foreach (ref c; _conns)
        if (c.active && c.closing && !c.leaving && _commands_used < commands_max)
        {
            ubyte[3] p;
            put16(p[0 .. 2], c.handle);
            p[2] = 0x13; // remote user terminated connection
            c.leaving = command(Op.disconnect, p);
            c.sent_at = get_time();
        }
    if (_commands_used > commands_max - 6)
        return;
    // Scanning takes air that a new link needs for its first packets.
    bool scan = _want_scan && !_want_connect && !_attempt;
    foreach (ref c; _conns)
        if (c.active && !c.announced)
            scan = false;
    if (_scan_changed && _scanning)
        scan = false; // the controller takes new parameters only while stopped
    if (scan != _scanning && !_scan_pending)
    {
        _scan_pending = true;
        if (scan)
        {
            ubyte[7] p = 0;
            p[0] = _scan.active;
            const limited = _limit_interval && _scan.window_ms * _limit_interval > _limit_window * _scan.interval_ms;
            put16(p[1 .. 3], units(limited ? _limit_interval : _scan.interval_ms, 625));
            put16(p[3 .. 5], units(limited ? _limit_window : _scan.window_ms, 625));
            command(Op.le_scan_parameters, p);
        }
        ubyte[2] on = [scan, _scan.filter_duplicates];
        command(Op.le_scan_enable, on);
        _scanning = scan;
        _scan_changed = false;
    }
    if (_want_connect && !_attempt && !_scanning && vacant() && command(Op.le_create_connection, _connection))
    {
        _want_connect = false;
        _attempt = Attempt.running;
    }
    if (_advertising && (!_want_advertising || _adv_changed))
    {
        static immutable ubyte[1] off = 0;
        command(Op.le_adv_enable, off);
        _advertising = false;
    }
    else if (_want_advertising && !_advertising)
    {
        ubyte[15] p = 0;
        put16(p[0 .. 2], _adv_interval);
        put16(p[2 .. 4], _adv_interval);
        p[4] = _adv_type;
        p[13] = 7; // every advertising channel
        command(Op.le_adv_parameters, p);
        command(Op.le_adv_data, _adv_data);
        command(Op.le_scan_response, _adv_response);
        static immutable ubyte[1] on = 1;
        command(Op.le_adv_enable, on);
        _advertising = true;
        _adv_changed = false;
    }
}

void packet(const(ubyte)[] p)
{
    if (p[0] == HciPacket.event)
        return event(p[1], p[3 .. $]);
    if (p.length < 5)
        return;
    const header = get16(p[1 .. 3]);
    if (auto c = find_handle(header & 0xfff))
        fragment(*c, (header & 0x3000) != 0x1000, p[5 .. $]);
}

void event(ubyte code, const(ubyte)[] p)
{
    switch (code)
    {
        case 0x05: // disconnection complete
            if (p.length >= 4 && !p[0])
            {
                if (p[3] == 0x3e && retry(get16(p[1 .. 3])))
                    break;
                if (p[3] != 0x13 && p[3] != 0x16) // neither side asked for it
                    log_warning("ble", "link lost, reason ", p[3]);
                closed(get16(p[1 .. 3]));
            }
            break;
        case 0x0e: // command complete
        case 0x0f: // command status
            if (p.length < 4)
            {
                if (_state == State.starting)
                    _state = State.failed;
                break;
            }
            if (code == 0x0e)
            {
                _credits = p[0];
                completed(get16(p[1 .. 3]), p[3], p[4 .. $]);
                break;
            }
            _credits = p[1];
            if (p[0])
                completed(get16(p[2 .. 4]), p[0], null);
            break;
        case 0x13: // number of completed packets
            foreach (i; 0 .. p.length ? p[0] : 0)
            {
                if (p.length < 5 + i * 4)
                    break;
                const n = get16(p[3 + i * 4 .. 5 + i * 4]);
                if (auto c = find_handle(get16(p[1 + i * 4 .. 3 + i * 4]) & 0xfff))
                {
                    const returned = n > c.in_flight ? c.in_flight : n;
                    c.in_flight -= returned;
                    _acl_credits += returned;
                }
            }
            break;
        case 0x3e:
            if (p.length)
                le_event(p[0], p[1 .. $]);
            break;
        case 0xff:
            if (_vendor)
                _vendor(p);
            break;
        default:
            break;
    }
}

void completed(ushort op, ubyte status, const(ubyte)[] p)
{
    if (status && op != Op.le_cancel_connection)
        log_warning("ble", "HCI command ", op, " failed, status ", status);
    if (_state == State.starting)
    {
        if (status || op != _setup || !setup_complete(p))
            _state = State.failed;
        return;
    }
    switch (op)
    {
        case Op.le_scan_enable:
            _scan_pending = false;
            if (status)
            {
                log_error("ble", "could not ", _scanning ? "start" : "stop", " the scan, status ", status);
                _want_scan = false;
                _scanning = false;
            }
            break;

        case Op.le_adv_enable:
            if (status)
            {
                log_error("ble", "advertising failed, status ", status);
                _want_advertising = _advertising = false;
            }
            break;

        case Op.le_create_connection:
            if (status)
                connect_failed();
            break;

        case Op.read_rssi:
            if (!status && p.length >= 3)
                if (auto c = find_handle(get16(p)))
                    c.rssi = cast(byte)p[2];
            break;

        default:
            break;
    }
}

bool setup_complete(const(ubyte)[] p)
{
    switch (_setup)
    {
        case Op.set_event_mask:
            // Some controllers start with every event enabled, and then replace connection complete with its enhanced form.
            static immutable ubyte[8] events = [0x13, 0, 0, 0, 0, 0, 0, 0]; // connection complete, advertising report, key request
            _setup = Op.le_set_event_mask;
            return command(_setup, events);

        case Op.le_set_event_mask:
            _setup = Op.read_address;
            break;

        case Op.read_address:
            if (p.length != 6)
                return false;
            foreach (i; 0 .. 6)
                _address[i] = p[5 - i];
            _setup = Op.le_read_buffer_size;
            break;

        case Op.le_read_buffer_size:
            if (p.length != 3)
                return false;
            if (p[2])
                return started(get16(p), p[2]);
            _setup = Op.read_buffer_size; // shared with BR/EDR
            break;

        case Op.read_buffer_size:
            return p.length == 7 && started(get16(p), get16(p[3 .. 5]));

        default:
            return false;
    }
    return command(_setup);
}

bool started(ushort size, uint count)
{
    if (!size || !count)
        return false;
    _acl_size = size > mtu_max + 4 ? mtu_max + 4 : size;
    _acl_credits = count;
    _state = State.ready;
    return true;
}

void connect_failed()
{
    const reported = _attempt == Attempt.running;
    _attempt = Attempt.none;
    if (reported && host_callbacks.conn)
        host_callbacks.conn(BLE(0), BLEConn.init, false, BLEError.timeout);
}

void le_event(ubyte code, const(ubyte)[] p)
{
    switch (code)
    {
        case 0x01: // connection complete
            if (p.length >= 18)
                connected(p);
            break;

        case 0x02: // advertising reports
            const generation = _generation;
            auto rest = p.length ? p[1 .. $] : null;
            while (rest.length >= 10 && rest.length >= 10 + rest[8] && _generation == generation)
            {
                report(rest[0 .. 10 + rest[8]]);
                rest = rest[10 + rest[8] .. $];
            }
            break;

        case 0x05: // the peer resumed encryption with a key this host never made
            if (p.length >= 2)
                command(Op.le_refuse_key, p[0 .. 2]);
            break;

        default:
            break;
    }
}

void report(const(ubyte)[] p)
{
    if (!host_callbacks.scan)
        return;
    if (p[8] > BLEAdvReport.data_buf.length)
    {
        ++_drops;
        return;
    }
    BLEAdvReport r;
    foreach (i; 0 .. 6)
        r.addr[i] = p[7 - i];
    r.addr_type = cast(BLEAddrType)(p[1] & 3);
    // A scan response carries no type of its own, so it must not claim the sender accepts connections.
    static immutable BLEAdvType[5] types = [BLEAdvType.connectable, BLEAdvType.connectable_direct,
        BLEAdvType.scannable, BLEAdvType.nonconnectable, BLEAdvType.nonconnectable];
    r.adv_type = types[p[0] < 5 ? p[0] : 3];
    r.rssi = p[$ - 1] == 127 ? -128 : cast(byte)p[$ - 1];
    r.tx_power = -128;
    r.data_len = p[8];
    r.data_buf[0 .. p[8]] = p[9 .. 9 + p[8]];
    host_callbacks.scan(BLE(0), r);
}

void connected(const(ubyte)[] p)
{
    const central = p[3] == 0;
    if (p[0])
    {
        if (central)
            connect_failed();
        return;
    }
    const cancelled = central && _attempt != Attempt.running;
    if (central)
        _attempt = Attempt.none;
    else
        _want_advertising = _advertising = false; // the controller stopped by itself
    const handle = get16(p[1 .. 3]) & 0xfff;
    auto c = vacant();
    if (!c)
    {
        ubyte[3] bye;
        put16(bye[0 .. 2], handle);
        bye[2] = 0x13;
        command(Op.disconnect, bye);
        return;
    }
    c.active = true;
    c.central = central;
    c.handle = handle;
    c.id = new_id();
    c.mtu = 23;
    c.rssi = -128;
    if (cancelled)
        c.closing = c.cancelled = true;
    else
        request(*c, Kind.mtu); // announced once the size is known
}

// The controller reports a link as soon as it has asked for one, and drops it when the peer misses the
// first six events. That is common enough to try again before reporting it.
bool retry(ushort handle)
{
    auto c = find_handle(handle);
    if (!c || !c.central || c.announced || c.closing || ++_attempts >= attempts_max)
        return false;
    _acl_credits += c.in_flight;
    c.in_flight = 0;
    release(*c);
    _want_connect = true;
    return true;
}

void closed(ushort handle)
{
    auto c = find_handle(handle);
    if (!c)
        return;
    _acl_credits += c.in_flight;
    c.in_flight = 0;
    c.closing = true;
    const generation = _generation;
    const conn = BLEConn(c.id);
    const announced = c.announced, reported = announced || (c.central && !c.cancelled);
    while (c.ops_used)
    {
        auto r = pop_request(*c);
        if (r.data.ptr)
            free(r.data);
        if (announced)
            finish(*c, r, null, BLEError.not_found);
        if (_generation != generation)
            return;
    }
    release(*c);
    if (host_callbacks.conn && reported)
        host_callbacks.conn(BLE(0), announced ? conn : BLEConn.init, false,
            announced ? BLEError.none : BLEError.timeout);
}

void fragment(ref Conn c, bool first, const(ubyte)[] p)
{
    if (first)
        c.rx_used = 0;
    if (c.rx_used + p.length > c.rx.length || (!first && !c.rx_used))
    {
        c.rx_used = 0;
        ++_drops;
        return;
    }
    c.rx[c.rx_used .. c.rx_used + p.length] = p[];
    c.rx_used += p.length;
    if (c.rx_used < 4)
        return;
    const length = get16(c.rx[0 .. 2]);
    if (c.rx_used < length + 4)
        return;
    c.rx_used = 0;
    auto body_ = c.rx[4 .. 4 + length];
    if (!length)
        return;
    switch (get16(c.rx[2 .. 4]))
    {
        case Channel.att:
            attribute(c, body_);
            break;
        case Channel.signalling:
            signal(c, body_);
            break;
        case Channel.security:
            // Pairing request or security request: pairing is not supported.
            static immutable ubyte[2] refusal = [5, 5];
            if (body_[0] == 1 || body_[0] == 11)
                send_l2cap(c, Channel.security, refusal);
            break;
        default:
            break;
    }
}

void signal(ref Conn c, const(ubyte)[] p)
{
    if (p.length < 4)
        return;
    if (p[0] == 0x12 && p.length >= 12)
    {
        const low = get16(p[4 .. 6]), high = get16(p[6 .. 8]), latency = get16(p[8 .. 10]), timeout = get16(p[10 .. 12]);
        const valid = low >= 6 && low <= high && high <= 3200 && latency < 500 && timeout >= 10 && timeout <= 3200 &&
            timeout * 4 > (1 + latency) * high;
        ubyte[6] answer = [0x13, p[1], 2, 0, !valid, 0];
        send_l2cap(c, Channel.signalling, answer);
        if (valid)
        {
            ubyte[14] u = 0;
            put16(u[0 .. 2], c.handle);
            u[2 .. 10] = p[4 .. 12];
            command(Op.le_update_connection, u);
        }
    }
    else if (p[0] == 0x14 || p[0] == 0x17)
    {
        ubyte[6] reject = [1, p[1], 2, 0, 0, 0]; // command not understood
        send_l2cap(c, Channel.signalling, reject);
    }
}

void attribute(ref Conn c, const(ubyte)[] p)
{
    if (p[0] == Att.notification || p[0] == Att.indication)
    {
        if (p.length < 3)
            return;
        if (p[0] == Att.indication)
        {
            static immutable ubyte[1] confirm = Att.confirmation;
            send_l2cap(c, Channel.att, confirm);
        }
        if (!c.announced)
            ++_drops;
        else if (host_callbacks.notify)
            host_callbacks.notify(BLE(0), BLEConn(c.id), get16(p[1 .. 3]), p[3 .. $]);
    }
    else if (p[0] == Att.mtu_req)
    {
        if (p.length >= 3)
            set_mtu(c, get16(p[1 .. 3]));
        ubyte[3] answer = [Att.mtu_rsp, mtu_max & 0xff, mtu_max >> 8];
        send_l2cap(c, Channel.att, answer);
    }
    else if (!(p[0] & 0x41) && p[0] != Att.confirmation)
    {
        // The peer is looking for attributes here. There are none.
        const search = p[0] == Att.find_info_req || p[0] == Att.find_type_req || p[0] == Att.read_type_req ||
            p[0] == Att.read_group_req;
        ubyte[5] answer = [Att.error, p[0], 0, 0, search ? 0x0a : 0x01];
        if (p.length >= 3)
            answer[2 .. 4] = p[1 .. 3];
        send_l2cap(c, Channel.att, answer);
    }
    else if ((p[0] & 1) && c.ops_used && c.sent)
        response(c, p);
}

void set_mtu(ref Conn c, ushort peer)
{
    if (peer >= 23)
        c.mtu = peer < mtu_max ? peer : mtu_max;
}

bool request(ref Conn c, Kind kind, ushort handle = 0, const(ubyte)[] data = null)
{
    // Leaves room for discovery to continue.
    if (c.closing || c.ops_used >= ops_max - (kind >= Kind.read))
        return false;
    ubyte[] copy;
    if (data.length)
    {
        copy = cast(ubyte[])alloc(data.length, 4);
        if (!copy.ptr)
            return false;
        copy[] = data[];
    }
    c.ops[(c.ops_first + c.ops_used++) % ops_max] = Request(kind, handle, copy);
    return true;
}

Request pop_request(ref Conn c)
{
    auto r = c.ops[c.ops_first];
    c.ops[c.ops_first] = Request.init;
    c.ops_first = (c.ops_first + 1) % ops_max;
    --c.ops_used;
    c.sent = false;
    return r;
}

bool transmit(ref Conn c, ref Request r)
{
    ubyte[mtu_max] p = void;
    size_t n;
    void range(Att op, ushort last)
    {
        p[0] = op;
        put16(p[1 .. 3], c.cursor);
        put16(p[3 .. 5], last);
        n = 5;
    }
    final switch (r.kind)
    {
        case Kind.mtu:
            p[0] = Att.mtu_req;
            put16(p[1 .. 3], mtu_max);
            n = 3;
            break;
        case Kind.services:
        case Kind.chars:
            range(r.kind == Kind.services ? Att.read_group_req : Att.read_type_req, 0xffff);
            put16(p[5 .. 7], r.kind == Kind.services ? 0x2800 : 0x2803);
            n = 7;
            break;
        case Kind.descriptors:
            range(Att.find_info_req, last_descriptor(*c.table, c.table.current));
            break;
        case Kind.read:
            p[0] = Att.read_req;
            put16(p[1 .. 3], r.handle);
            n = 3;
            break;
        case Kind.write:
        case Kind.subscribe:
            p[0] = Att.write_req;
            put16(p[1 .. 3], r.handle);
            p[3 .. 3 + r.data.length] = r.data[];
            n = 3 + r.data.length;
            break;
    }
    return send_l2cap(c, Channel.att, p[0 .. n]);
}

void response(ref Conn c, const(ubyte)[] p)
{
    static immutable ubyte[7] expected = [Att.mtu_rsp, Att.read_group_rsp, Att.read_type_rsp, Att.find_info_rsp,
        Att.read_rsp, Att.write_rsp, Att.write_rsp];
    const kind = c.ops[c.ops_first].kind;
    if (p[0] != Att.error && p[0] != expected[kind])
        return;
    auto r = pop_request(c);
    if (r.data.ptr)
        free(r.data);

    auto error = BLEError.none;
    ubyte code;
    if (p[0] == Att.error)
    {
        code = p.length >= 5 ? p[4] : 0;
        switch (code)
        {
            case 0x02, 0x03, 0x08:
                error = BLEError.access_denied;
                break;
            case 0x05, 0x0c, 0x0f:
                error = BLEError.auth_failed;
                break;
            default:
                error = BLEError.protocol;
        }
    }

    switch (kind)
    {
        case Kind.mtu:
            if (!error && p.length >= 3)
                set_mtu(c, get16(p[1 .. 3]));
            if (c.closing)
                break;
            c.announced = true;
            if (host_callbacks.conn)
                host_callbacks.conn(BLE(0), BLEConn(c.id), true, BLEError.none);
            break;
        case Kind.services:
        case Kind.chars:
        case Kind.descriptors:
            // "Attribute not found" marks the end of each search.
            if (error && code != 0x0a)
                finish(c, r, null, error);
            else
                discovered(c, r, error ? null : p);
            break;
        default:
            finish(c, r, p[1 .. $], error);
    }
}

// Reports a request that ended. The callback may close the host.
void finish(ref Conn c, ref Request r, const(ubyte)[] data, BLEError error)
{
    const conn = BLEConn(c.id);
    switch (r.kind)
    {
        case Kind.read:
            if (host_callbacks.read)
                host_callbacks.read(BLE(0), conn, r.handle, error ? null : data, error);
            break;
        case Kind.write:
            if (host_callbacks.write)
                host_callbacks.write(BLE(0), conn, r.handle, error);
            break;
        case Kind.subscribe:
            if (error)
                log_error("ble", "could not write descriptor ", r.handle, ", error ", cast(uint)error);
            break;
        case Kind.mtu:
            break;
        default:
            auto t = c.table;
            c.table = null;
            if (!error && !keep_notifiers(c, t.chars[0 .. t.num_chars]))
                error = BLEError.internal;
            c.discovering = false;
            if (host_callbacks.discover)
                host_callbacks.discover(BLE(0), conn, error ? null : t.chars[0 .. t.num_chars], error);
            free((cast(void*)t)[0 .. Table.sizeof]);
    }
}

bool keep_notifiers(ref Conn c, const(BLEGattChar)[] chars)
{
    free(c.notifiers);
    c.notifiers = null;
    size_t n;
    foreach (ref ch; chars)
        n += ch.cccd_handle != 0;
    if (!n)
        return true;
    c.notifiers = cast(Notifier[])allocate(n * Notifier.sizeof);
    if (!c.notifiers.ptr)
        return false;
    n = 0;
    foreach (ref ch; chars)
        if (ch.cccd_handle)
            c.notifiers[n++] = Notifier(ch.handle, ch.cccd_handle, !(ch.properties & GattCharProps.notify));
    return true;
}

void discovered(ref Conn c, ref Request r, const(ubyte)[] p)
{
    auto t = c.table;
    bool more;
    ushort last;
    if (r.kind == Kind.descriptors)
    {
        // Each entry is a handle and a UUID of either size.
        const step = p.length >= 2 && p[1] == 1 ? 4 : 18;
        for (size_t at = 2; at + step <= p.length; at += step)
        {
            last = get16(p[at .. at + 2]);
            if (step == 4 && get16(p[at + 2 .. at + 4]) == 0x2902)
                t.chars[t.current].cccd_handle = last;
        }
        more = last >= c.cursor && last < last_descriptor(*t, t.current) && !t.chars[t.current].cccd_handle;
    }
    else if (p.length >= 2)
    {
        const services = r.kind == Kind.services;
        const size_t step = p[1], head = services ? 4 : 5;
        if (step == head + 2 || step == head + 16)
            for (size_t at = 2; at + step <= p.length; at += step)
            {
                const e = p[at .. at + step];
                last = services ? get16(e[2 .. 4]) : get16(e[0 .. 2]);
                if (services ? t.num_services == services_max : t.num_chars == chars_max)
                {
                    t.overflow = true;
                    break;
                }
                if (services)
                    t.services[t.num_services++] = Service(get16(e[0 .. 2]), last, uuid(e[4 .. $]));
                else
                {
                    auto ch = &t.chars[t.num_chars++];
                    *ch = BLEGattChar(get16(e[3 .. 5]), 0, GUID.init, uuid(e[5 .. $]), cast(GattCharProps)e[2]);
                    foreach (ref s; t.services[0 .. t.num_services])
                        if (last >= s.first && last <= s.last)
                            ch.service_uuid = s.uuid;
                }
            }
        more = last >= c.cursor && last != 0xffff && !t.overflow;
    }

    auto kind = r.kind;
    if (t.overflow)
        log_warning("ble", "the peer has more attributes than fit");
    if (more)
        c.cursor = cast(ushort)(last + 1);
    else if (t.overflow)
    {
        // An incomplete table would look like missing features.
        t.overflow = false;
        return finish(c, r, null, BLEError.protocol);
    }
    else if (kind == Kind.services)
    {
        kind = Kind.chars;
        c.cursor = 1;
    }
    else
    {
        t.current = kind == Kind.chars ? 0 : t.current + 1;
        kind = Kind.descriptors;
        for (; t.current < t.num_chars; ++t.current)
        {
            c.cursor = cast(ushort)(t.chars[t.current].handle + 1);
            if ((t.chars[t.current].properties & (GattCharProps.notify | GattCharProps.indicate)) &&
                c.cursor && c.cursor <= last_descriptor(*t, t.current))
                break;
        }
        if (t.current == t.num_chars)
            return finish(c, r, null, BLEError.none);
    }
    request(c, kind);
}

// Descriptors run up to the next characteristic's declaration, or the end of the service.
ushort last_descriptor(ref const Table t, uint index)
{
    const handle = t.chars[index].handle;
    ushort last = 0xffff;
    foreach (ref s; t.services[0 .. t.num_services])
        if (handle >= s.first && handle <= s.last)
            last = s.last;
    foreach (ref ch; t.chars[0 .. t.num_chars])
        if (ch.handle > handle && ch.handle - 2 < last)
            last = cast(ushort)(ch.handle - 2);
    return last;
}

GUID uuid(const(ubyte)[] le)
{
    GUID g = GUID(0, 0, 0x1000, [0x80, 0, 0, 0x80, 0x5f, 0x9b, 0x34, 0xfb]);
    if (le.length == 2)
    {
        g.data1 = get16(le);
        return g;
    }
    g.data1 = get16(le[12 .. 14]) | get16(le[14 .. 16]) << 16;
    g.data2 = get16(le[10 .. 12]);
    g.data3 = get16(le[8 .. 10]);
    foreach (i; 0 .. 8)
        g.data4[i] = le[7 - i];
    return g;
}


version (unittest)
{
    // A controller and one peer with a heart rate style service.
    __gshared ubyte[64][32] sent;
    __gshared uint[32] sent_length;
    __gshared uint sent_used;
    __gshared bool full, out_of_memory;
    __gshared BLEAdvReport seen;
    __gshared uint reports, connects, failures, disconnects, discoveries, notifications;
    __gshared BLEConn link;
    __gshared BLEGattChar[4] found;
    __gshared size_t found_count;
    __gshared BLEError last_error;
    __gshared ubyte[8] value;
    __gshared size_t value_length;

    bool test_send(const(ubyte)[] p)
    {
        if (full)
            return false;
        sent[sent_used][0 .. p.length] = p[];
        sent_length[sent_used++] = cast(uint)p.length;
        return true;
    }

    const(ubyte)[] last_sent()
        => sent[sent_used - 1][0 .. sent_length[sent_used - 1]];

    void hci(const(ubyte)[] bytes...)
    {
        while (bytes.length)
            bytes = bytes[host_receive(bytes) .. $];
    }

    void complete(ushort op, const(ubyte)[] result...)
    {
        ubyte[40] p = void;
        const ubyte[6] head = [4, 0x0e, cast(ubyte)(3 + result.length), 1, cast(ubyte)op, cast(ubyte)(op >> 8)];
        p[0 .. 6] = head;
        p[6 .. 6 + result.length] = result[];
        hci(p[0 .. 6 + result.length]);
    }

    void att(const(ubyte)[] pdu...)
    {
        ubyte[80] p = void;
        const n = cast(ubyte)pdu.length;
        const ubyte[9] head = [2, 0x40, 0x20, cast(ubyte)(n + 4), 0, n, 0, 4, 0];
        p[0 .. 9] = head;
        p[9 .. 9 + n] = pdu[];
        hci(p[0 .. 9 + n]);
    }

    void start_test()
    {
        host_stop();
        sent_used = reports = connects = failures = disconnects = discoveries = notifications = 0;
        full = false;
        _next_id = 0;
        host_callbacks.scan = (BLE, ref const BLEAdvReport r) { seen = r; ++reports; };
        host_callbacks.conn = (BLE, BLEConn c, bool up, BLEError) {
            if (up)
            {
                ++connects;
                link = c;
            }
            else if (c.is_valid)
                ++disconnects;
            else
                ++failures;
        };
        host_callbacks.discover = (BLE, BLEConn, const(BLEGattChar)[] c, BLEError e) {
            ++discoveries;
            last_error = e;
            found_count = c.length;
            foreach (i, ref ch; c)
                found[i] = ch;
        };
        host_callbacks.read = (BLE, BLEConn, ushort, const(ubyte)[] d, BLEError e) {
            last_error = e;
            value_length = d.length;
            value[0 .. d.length] = d[];
        };
        host_callbacks.write = (BLE, BLEConn, ushort, BLEError e) { last_error = e; ++value_length; };
        host_callbacks.notify = (BLE, BLEConn, ushort, const(ubyte)[] d) { ++notifications; value[0 .. d.length] = d[]; };
        host_start(&test_send);
        complete(Op.set_event_mask, 0);
        complete(Op.le_set_event_mask, 0);
        complete(Op.read_address, 0, 6, 5, 4, 3, 2, 1);
        complete(Op.le_read_buffer_size, 0, 27, 0, 4);
        assert(host_ready);
        static immutable ubyte[6] address = [1, 2, 3, 4, 5, 6];
        assert(host_address == address);
    }

    void join_test()
    {
        ubyte[6] peer = [0xc0, 1, 2, 3, 4, 5];
        BLEConnConfig cfg;
        assert(host_connect(peer, BLEAddrType.random_static, cfg));
        assert(!host_connect(peer, BLEAddrType.random_static, cfg));
        assert(get16(last_sent[1 .. 3]) == Op.le_create_connection && last_sent[9] == 1 && last_sent[10] == 5);
        hci(4, 0x0f, 4, 0, 1, 0x0d, 0x20);
        hci(4, 0x3e, 19, 1, 0, 0x40, 0, 0, 1, 5, 4, 3, 2, 1, 0xc0, 24, 0, 0, 0, 0xf4, 1, 0);
        // The connection is announced after the packet size is agreed.
        assert(connects == 0 && last_sent[9] == Att.mtu_req);
        hci(4, 0x13, 5, 1, 0x40, 0, 1, 0);
        att(Att.mtu_rsp, 185, 0);
        assert(connects == 1 && host_mtu(link) == 185);
    }
}

unittest
{
    start_test();
    foreach (failure; 0 .. 7)
    {
        host_stop();
        sent_used = 0;
        host_start(&test_send);
        assert(host_address == (ubyte[6]).init);
        complete(Op.set_event_mask, cast(ubyte)(failure == 0));
        complete(Op.le_set_event_mask, cast(ubyte)(failure == 1));
        if (failure == 2)
            complete(Op.read_address, 1);
        else if (failure == 3)
            complete(Op.read_address, 0, 1, 2, 3, 4, 5);
        else
            complete(Op.read_address, 0, 6, 5, 4, 3, 2, 1);
        if (failure == 4)
            complete(Op.le_read_buffer_size, 0, 27, 0);
        if (failure == 5)
            complete(Op.le_read_buffer_size, 1);
        if (failure == 6)
        {
            complete(Op.le_read_buffer_size, 0, 0, 0, 0);
            complete(Op.read_buffer_size, 0, 27, 0, 0, 4, 0);
        }
        complete(Op.le_read_buffer_size, 0, 27, 0, 4);
        assert(host_failed && !host_ready);
    }
    host_stop();
    host_start(&test_send);
    complete(Op.set_event_mask, 0);
    complete(Op.le_set_event_mask, 0);
    complete(Op.read_address, 0, 6, 5, 4, 3, 2, 1);
    complete(Op.le_read_buffer_size, 0, 0, 0, 0);
    assert(!host_ready && get16(last_sent[1 .. 3]) == Op.read_buffer_size);
    complete(Op.read_buffer_size, 0, 27, 0, 0, 4, 0, 0, 0);
    assert(host_ready);
    host_stop();
}

unittest
{
    start_test();
    join_test();
    full = true;
    ubyte[40] old = 0xaa;
    assert(send_l2cap(*find_handle(0x40), Channel.att, old));
    pump();
    assert(_acl_used == 2);
    closed(0x40);
    assert(!_acl_used);
    full = false;
    connects = 0;
    const before = sent_used;
    join_test();
    assert(sent_used == before + 2 && last_sent[9] == Att.mtu_req);
    host_stop();
}

unittest
{
    // A driver's queue outlives a link, whose handle the controller may give to the next one.
    __gshared ubyte[8][4] queue;
    __gshared uint queued;
    static void drop(ushort handle) nothrow @nogc
    {
        uint kept;
        foreach (i; 0 .. queued)
            if (!is_acl_for(queue[i][], handle))
                queue[kept++] = queue[i];
        queued = kept;
    }
    start_test();
    _forget = &drop;
    join_test();
    queue[0] = [2, 0x40, 0x20, 1, 0, 0xaa, 0, 0];
    queue[1] = [1, 0x40, 0x20, 0, 0, 0, 0, 0];
    queue[2] = [2, 0x41, 0x20, 1, 0, 0xbb, 0, 0];
    queue[3] = [2, 0x40, 0x10, 1, 0, 0xcc, 0, 0];
    queued = 4;
    closed(0x40);
    assert(queued == 2 && queue[0][0] == HciPacket.command && queue[1][1] == 0x41);
    connects = 0;
    join_test();
    assert(queued == 2);
    host_stop();
    _forget = null;
}

unittest
{
    // Scanning starts when the controller is ready, and survives split and joined input.
    start_test();
    BLEScanConfig scan;
    host_scan_start(scan);
    assert(get16(last_sent[1 .. 3]) == Op.le_scan_parameters && last_sent[4] == 1 && get16(last_sent[5 .. 7]) == 160);
    complete(Op.le_scan_parameters, 0);
    assert(get16(last_sent[1 .. 3]) == Op.le_scan_enable && last_sent[4] == 1);
    complete(Op.le_scan_enable, 0);
    static immutable ubyte[17] advert = [4, 0x3e, 14, 2, 1, 0, 1, 1, 2, 3, 4, 5, 0xc6, 2, 0xaa, 0xbb, 0xd0];
    hci(advert[0 .. 5]);
    hci(advert[5 .. $]);
    assert(reports == 1 && seen.addr[0] == 0xc6 && seen.rssi == -48 && seen.data == advert[14 .. 16]);
    assert(seen.adv_type == BLEAdvType.connectable && seen.addr_type == BLEAddrType.random_static);
    ubyte[34] twice;
    twice[0 .. 17] = advert[];
    twice[17 .. 34] = advert[];
    twice[22] = 4;
    hci(twice);
    assert(reports == 3 && seen.adv_type == BLEAdvType.nonconnectable);

    // A connection attempt pauses the scan, and its end resumes it.
    ubyte[6] peer;
    BLEConnConfig cfg;
    assert(host_connect(peer, BLEAddrType.public_, cfg));
    assert(get16(last_sent[1 .. 3]) == Op.le_scan_enable && last_sent[4] == 0);
    complete(Op.le_scan_enable, 0);
    assert(get16(last_sent[1 .. 3]) == Op.le_create_connection);
    hci(4, 0x0f, 4, 0, 1, 0x0d, 0x20);
    host_connect_cancel();
    assert(get16(last_sent[1 .. 3]) == Op.le_cancel_connection);
    complete(Op.le_cancel_connection, 0);
    hci(4, 0x3e, 19, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    assert(failures == 0 && get16(last_sent[1 .. 3]) == Op.le_scan_parameters);
    complete(Op.le_scan_parameters, 0);
    complete(Op.le_scan_enable, 0);

    // A link the peer never joined is asked for again, up to the limit, with the scan still paused.
    assert(host_connect(peer, BLEAddrType.public_, cfg));
    complete(Op.le_scan_enable, 0);
    foreach (i; 0 .. attempts_max)
    {
        assert(get16(last_sent[1 .. 3]) == Op.le_create_connection && failures == 0);
        hci(4, 0x0f, 4, 0, 1, 0x0d, 0x20);
        hci(4, 0x3e, 19, 1, 0, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 24, 0, 0, 0, 0xf4, 1, 0);
        assert(last_sent[9] == Att.mtu_req);
        hci(4, 0x05, 4, 0, 0x40, 0, 0x3e);
    }
    assert(failures == 1 && get16(last_sent[1 .. 3]) == Op.le_scan_parameters);
    host_stop();
    assert(!host_ready);

    // A limit lowers the scan's share of the air. It takes effect through a restart.
    start_test();
    host_scan_start(scan);
    complete(Op.le_scan_parameters, 0);
    complete(Op.le_scan_enable, 0);
    host_scan_limit(130, 30);
    assert(get16(last_sent[1 .. 3]) == Op.le_scan_enable && last_sent[4] == 0);
    complete(Op.le_scan_enable, 0);
    assert(get16(last_sent[1 .. 3]) == Op.le_scan_parameters);
    assert(get16(last_sent[5 .. 7]) == 208 && get16(last_sent[7 .. 9]) == 48);
    host_scan_limit(0, 0);
}

unittest
{
    start_test();
    join_test();
    out_of_memory = true;
    assert(!host_discover(link) && last_sent[9] == Att.mtu_req);
    out_of_memory = false;
    assert(host_discover(link) && !host_discover(link));
    assert(last_sent[9] == Att.read_group_req);
    att(Att.read_group_rsp, 6, 1, 0, 9, 0, 0x0d, 0x18);
    assert(last_sent[9] == Att.read_group_req && last_sent[10] == 10);
    att(Att.error, Att.read_group_req, 10, 0, 0x0a);
    assert(last_sent[9] == Att.read_type_req && last_sent[10] == 1);
    att(Att.read_type_rsp, 7, 2, 0, 0x10, 3, 0, 0x37, 0x2a, 6, 0, 0x0a, 7, 0, 0x38, 0x2a);
    assert(last_sent[10] == 7);
    hci(4, 0x13, 5, 1, 0x40, 0, 4, 0);
    att(Att.error, Att.read_type_req, 7, 0, 0x0a);
    // Only the first can notify. Its descriptors end before the next declaration.
    assert(last_sent[9] == Att.find_info_req && last_sent[10] == 4 && last_sent[12] == 5);
    att(Att.find_info_rsp, 1, 4, 0, 2, 0x29);
    assert(discoveries == 1 && !last_error && found_count == 2);
    assert(found[0].handle == 3 && found[0].cccd_handle == 4 && found[1].handle == 7 && !found[1].cccd_handle);
    assert(found[0].service_uuid.data1 == 0x180d && found[1].char_uuid.data1 == 0x2a38);

    // The controller's buffers hold four packets. The rest wait for it to report progress.
    hci(4, 0x13, 5, 1, 0x40, 0, 4, 0);
    assert(host_read(link, 7) && host_read(link, 8));
    assert(last_sent[9] == Att.read_req && last_sent[10] == 7);
    att(Att.read_rsp, 5, 6);
    assert(value_length == 2 && value[1] == 6 && last_sent[10] == 8);
    att(Att.error, Att.read_req, 8, 0, 5);
    assert(last_error == BLEError.auth_failed && !value_length);

    assert(host_subscribe(link, 3, true) && !host_subscribe(link, 7, true));
    assert(last_sent[9] == Att.write_req && last_sent[10] == 4 && last_sent[12] == 1);
    att(Att.write_rsp);
    att(Att.notification, 3, 0, 72);
    assert(notifications == 1 && value[0] == 72);

    // A value longer than one controller packet travels in pieces.
    ubyte[30] data = 9;
    const before = sent_used;
    hci(4, 0x13, 5, 1, 0x40, 0, 4, 0);
    assert(host_write(link, 7, data, true) && sent_used == before + 2);
    assert(sent[before][2] == 0 && sent[before + 1][2] == 0x10 && sent[before + 1][3] == 10);
    att(Att.write_rsp);
    assert(!last_error);

    hci(4, 0x13, 5, 1, 0x40, 0, 4, 0);

    // The peer's own requests get a definite answer, and it may not pair.
    att(Att.read_type_req, 1, 0, 0xff, 0xff, 3, 0x28);
    assert(last_sent[9] == Att.error && last_sent[13] == 0x0a);
    hci(2, 0x40, 0x20, 6, 0, 2, 0, 6, 0, 11, 1);
    assert(last_sent[7] == Channel.security && last_sent[9] == 5);

    // Work still waiting at the end fails before the link is reported closed.
    assert(host_read(link, 7));
    last_error = BLEError.none;
    hci(4, 0x05, 4, 0, 0x40, 0, 8);
    assert(last_error == BLEError.not_found && disconnects == 1);
    assert(!host_read(link, 7));
    host_stop();
}

unittest
{
    // A link is closed, and a connection attempt withdrawn, even if the command queue has no room at first.
    static void fill()
    {
        while (_commands_used < commands_max)
            host_rssi(link);
    }
    static void drain(Op last)
    {
        foreach (i; 0 .. commands_max + 1)
        {
            assert(get16(last_sent[1 .. 3]) == Op.read_rssi);
            sent_used = 0;
            complete(Op.read_rssi, 0);
        }
        assert(sent_used == 1 && get16(last_sent[1 .. 3]) == last);
    }

    start_test();
    join_test();
    ubyte[6] peer;
    BLEConnConfig cfg;
    assert(host_connect(peer, BLEAddrType.public_, cfg));
    hci(4, 0x0f, 4, 0, 1, 0x0d, 0x20);
    host_rssi(link);
    fill();
    host_connect_cancel();
    drain(Op.le_cancel_connection);
    complete(Op.le_cancel_connection, 0);
    hci(4, 0x3e, 19, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    assert(!failures);

    host_rssi(link);
    fill();
    assert(host_disconnect(link) && host_disconnect(link));
    drain(Op.disconnect);
    assert(last_sent[4] == 0x40 && last_sent[6] == 0x13);
    hci(4, 0x0f, 4, 0, 1, 6, 4);
    host_service();
    assert(sent_used == 1 && !disconnects);
    hci(4, 0x05, 4, 0, 0x40, 0, 0x16);
    assert(disconnects == 1 && !host_disconnect(link));

    // A controller that never closes the link has failed.
    start_test();
    join_test();
    assert(host_disconnect(link) && get16(last_sent[1 .. 3]) == Op.disconnect);
    hci(4, 0x0f, 4, 0x0c, 1, 6, 4);
    host_service();
    assert(!host_failed);
    _conns[0].sent_at -= 41.seconds;
    host_service();
    assert(host_failed);
    host_stop();
}

unittest
{
    // A cancelled attempt that connects anyway is closed unreported, and the next peer waits for it to end.
    static ubyte[6] peer(ubyte last)
        => [1, 2, 3, 4, 5, last];
    static void success(ubyte handle)
    {
        hci(4, 0x3e, 19, 1, 0, handle, 0, 0, 0, 0, 0, 0, 0, 0, 0, 24, 0, 0, 0, 0xf4, 1, 0);
    }
    BLEConnConfig cfg;

    foreach (busy; 0 .. 2)
    {
        // The link is reported while the cancel is on its way, or while the queue has no room for it.
        start_test();
        assert(host_connect(peer(1), BLEAddrType.public_, cfg));
        hci(4, 0x0f, 4, 0, 1, 0x0d, 0x20);
        while (busy && _commands_used < commands_max)
            command(Op.read_rssi);
        host_connect_cancel();
        if (busy)
            success(0x41);
        assert(host_connect(peer(2), BLEAddrType.public_, cfg) && !host_connect(peer(3), BLEAddrType.public_, cfg));
        if (!busy)
            success(0x41);

        uint cancels, creates, closes, before;
        do
        {
            before = sent_used;
            const op = get16(last_sent[1 .. 3]);
            cancels += op == Op.le_cancel_connection;
            creates += op == Op.le_create_connection && last_sent[10] == 2;
            closes += op == Op.disconnect && last_sent[4] == 0x41;
            hci(4, 0x0f, 4, 0, 1, cast(ubyte)op, cast(ubyte)(op >> 8));
        }
        while (sent_used != before);
        assert(cancels == !busy && creates == 1 && closes == 1);
        hci(4, 0x05, 4, 0, 0x41, 0, 0x16);
        assert(!connects && !failures && !disconnects);
        success(0x40);
        att(Att.mtu_rsp, 185, 0);
        assert(connects == 1 && !failures);
    }

    // The same while the packet size is being agreed. The peer's late answer does not announce the link.
    start_test();
    assert(host_connect(peer(1), BLEAddrType.public_, cfg));
    hci(4, 0x0f, 4, 0, 1, 0x0d, 0x20);
    success(0x40);
    assert(last_sent[9] == Att.mtu_req && !host_connect(peer(2), BLEAddrType.public_, cfg));
    host_connect_cancel();
    assert(get16(last_sent[1 .. 3]) == Op.disconnect);
    assert(host_connect(peer(2), BLEAddrType.public_, cfg));
    att(Att.mtu_rsp, 185, 0);
    assert(!connects);
    hci(4, 0x0f, 4, 0, 1, 6, 4);
    assert(get16(last_sent[1 .. 3]) == Op.le_create_connection && last_sent[10] == 2);
    hci(4, 0x0f, 4, 0, 1, 0x0d, 0x20);
    hci(4, 0x05, 4, 0, 0x40, 0, 0x3e);
    assert(!connects && !failures && !disconnects);
    success(0x40);
    att(Att.mtu_rsp, 185, 0);
    assert(connects == 1 && !failures);

    // One withdrawn while the scan still starts never reaches the controller.
    start_test();
    BLEScanConfig scan;
    host_scan_start(scan);
    assert(host_connect(peer(1), BLEAddrType.public_, cfg));
    host_connect_cancel();
    assert(host_connect(peer(2), BLEAddrType.public_, cfg));
    complete(Op.le_scan_parameters, 0);
    complete(Op.le_scan_enable, 0);
    assert(get16(last_sent[1 .. 3]) == Op.le_scan_enable && !last_sent[4]);
    complete(Op.le_scan_enable, 0);
    assert(get16(last_sent[1 .. 3]) == Op.le_create_connection && last_sent[10] == 2);
    host_stop();
}

unittest
{
    // A full transport keeps everything in order, and closing from a callback is safe.
    start_test();
    full = true;
    BLEAdvConfig adv;
    static immutable ubyte[3] flags = [2, 1, 6];
    adv.adv_data = flags;
    assert(host_adv_start(adv));
    const before = sent_used;
    full = false;
    host_service();
    assert(sent_used == before + 1 && get16(last_sent[1 .. 3]) == Op.le_adv_parameters);
    complete(Op.le_adv_parameters, 0);
    assert(get16(last_sent[1 .. 3]) == Op.le_adv_data && last_sent[4] == 3 && last_sent[7] == 6);
    complete(Op.le_adv_data, 0);
    complete(Op.le_scan_response, 0);
    assert(get16(last_sent[1 .. 3]) == Op.le_adv_enable && last_sent[4] == 1);
    complete(Op.le_adv_enable, 0);

    // Every other kind of advertisement reaches the controller as asked for.
    static immutable BLEAdvType[3] types = [BLEAdvType.scannable, BLEAdvType.nonconnectable, BLEAdvType.connectable];
    foreach (type; types)
    {
        adv.adv_type = type;
        assert(host_adv_start(adv));
        assert(get16(last_sent[1 .. 3]) == Op.le_adv_enable && last_sent[4] == 0);
        complete(Op.le_adv_enable, 0);
        assert(get16(last_sent[1 .. 3]) == Op.le_adv_parameters && last_sent[8] == type && last_sent[17] == 7);
        complete(Op.le_adv_parameters, 0);
        complete(Op.le_adv_data, 0);
        complete(Op.le_scan_response, 0);
        assert(get16(last_sent[1 .. 3]) == Op.le_adv_enable && last_sent[4] == 1);
        complete(Op.le_adv_enable, 0);
    }
    const count = sent_used;
    adv.adv_type = BLEAdvType.connectable_direct;
    assert(!host_adv_start(adv) && sent_used == count);

    // A controller that only scans refuses them all.
    assert(!can_advertise(BLEAdvType.connectable, 0) && !can_advertise(BLEAdvType.nonconnectable, 0));

    join_test();
    host_callbacks.notify = (BLE, BLEConn, ushort, const(ubyte)[]) { host_stop(); };
    att(Att.notification, 3, 0, 72);
    assert(!host_ready);

    // Input that is not HCI, or too long to keep, does not derail the next packet.
    HciReader r;
    assert(!r.put(0) && !r.put(0xff));
    static immutable ubyte[5] oversized = [2, 0, 0, 0x2c, 1];
    foreach (b; oversized)
        assert(!r.put(b));
    foreach (i; 0 .. 300)
        assert(!r.put(4));
    static immutable ubyte[4] event = [4, 0x0f, 1, 7];
    foreach (i, b; event)
        assert(r.put(b) == (i == 3));
    assert(r.packet == event);
}

unittest
{
    // The driver hears about each earlier deadline, as it may have nothing else to call the host for.
    __gshared uint wakes;
    start_test();
    join_test();
    _wake = () { ++wakes; };
    scope (exit) _wake = null;
    host_service();
    assert(!host_deadline() && !wakes);
    BLEScanConfig scan;
    host_scan_start(scan);
    assert(wakes == 1 && host_deadline() == _command_at + 4.seconds);
    complete(Op.le_scan_parameters, 0);
    complete(Op.le_scan_enable, 0);
    assert(!host_deadline());

    // A request without memory for its packet is sent later.
    wakes = 0;
    out_of_memory = true;
    const before = sent_used;
    assert(host_read(link, 7) && sent_used == before);
    assert(wakes == 1 && host_deadline() && host_deadline() <= get_time() + 100.msecs);
    out_of_memory = false;
    host_service();
    assert(sent_used == before + 1 && last_sent[9] == Att.read_req && host_deadline() > get_time() + 1.seconds);
    att(Att.read_rsp, 1);

    // A controller that never answers an accepted command has failed by its deadline.
    wakes = 0;
    host_scan_stop();
    assert(wakes == 1 && host_deadline() == _command_at + 4.seconds);
    _command_at = get_time() - 5.seconds;
    assert(host_deadline() < get_time());
    host_service();
    assert(host_failed && !host_deadline());
    host_stop();
}
