/// Bluetooth LE controllers that speak HCI. Their host is up to the caller.
///
/// A packet is whole, starts with its type, and is valid only during the call. Everything here runs on the main loop.
/// Each driver offers:
///
///     bool ble_hci_open(uint port, HciReady ready)
///     bool ble_hci_close(uint port)                       Keep servicing and calling it until it returns true.
///     HciState ble_hci_state(uint port)
///     bool ble_hci_send(uint port, const(ubyte)[] packet) Returns false if it does not fit yet.
///     bool ble_hci_service(uint port, scope HciReceive receive)
///     MonoTime ble_hci_deadline(uint port)
///     HciScanTime ble_hci_scan_time(uint port, bool links_open)
///     uint ble_hci_take_drops(uint port)
///
/// `ready` asks for a service pass and may come from an interrupt. So do a true result from ble_hci_service, and
/// ble_hci_deadline, where MonoTime.init means never. A pass is due when the state or the scan time has changed, and when
/// a refused packet may fit. `receive` may send, but may not close the controller.
module urt.driver.ble_hci;

version (AmebaD)
    public import urt.driver.ameba.ble;
else version (BekenNative)
    public import urt.driver.bk7231.ble;
else version (BK7258)
    public import urt.driver.bk7258.ble;
else version (BL808_M0)
    public import urt.driver.bl808_m0.ble;
else version (BL618Ble)
    public import urt.driver.bl618.ble;
else
{
    enum uint num_ble_hci = 0;
    enum uint ble_hci_links = 0;
}

nothrow @nogc:


enum HciPacket : ubyte
{
    command = 1,
    acl = 2,
    event = 4,
}

enum HciState : ubyte
{
    starting,
    running,    // the controller has been reset, and is ready for its host
    failed,     // closing and opening it tries again
}

/// How much of the time to scan, in milliseconds, so that links and other users of the radio get their share.
struct HciScanTime
{
    ushort interval = 100, window = 50;
}

alias HciReady = void function() nothrow @nogc;
alias HciReceive = void delegate(const(ubyte)[] packet) nothrow @nogc;


package:

/// Limits the packets or pieces of data handled in one service pass.
enum uint hci_batch = 32;

/// The handle of the link that an event reports closed, or ushort.max. The controller can give it to the next link at once,
/// so a driver first drops what it still holds for the old one.
ushort closed_link(const(ubyte)[] packet)
    => packet.length >= 7 && packet[0] == HciPacket.event && packet[1] == 0x05 && !packet[3] ?
        (packet[4] | packet[5] << 8) & 0xfff : ushort.max;

/// Whether a packet carries data for a link.
bool is_acl_for(const(ubyte)[] packet, ushort handle)
    => packet.length >= 3 && packet[0] == HciPacket.acl && ((packet[1] | packet[2] << 8) & 0xfff) == handle;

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


unittest
{
    // Input that is not HCI, or too long to keep, does not derail the next packet.
    HciReader r;
    assert(!r.put(0) && !r.put(0xff));
    static immutable ubyte[5] oversized = [2, 0, 0, 0x2c, 1];
    foreach (b; oversized)
        assert(!r.put(b));
    foreach (i; 0 .. 300)
        assert(!r.put(4));
    static immutable ubyte[7] closed = [4, 0x05, 4, 0, 0x41, 0, 0x13];
    foreach (i, b; closed)
        assert(r.put(b) == (i == 6));
    assert(r.packet == closed && closed_link(r.packet) == 0x41);

    static immutable ubyte[7] refused = [4, 0x05, 4, 2, 0x41, 0, 0];
    static immutable ubyte[7] other = [4, 0x0e, 4, 0, 0x41, 0, 0];
    assert(closed_link(refused) == ushort.max && closed_link(other) == ushort.max);

    static immutable ubyte[6] data = [2, 0x41, 0x20, 1, 0, 0xaa];
    static immutable ubyte[4] command = [1, 0x41, 0x20, 0];
    assert(is_acl_for(data, 0x41) && !is_acl_for(data, 0x40) && !is_acl_for(command, 0x41));
}
