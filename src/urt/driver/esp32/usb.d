// ESP32 USB-Serial-JTAG: a fixed-function device port. The silicon enumerates and configures itself as Espressif's CDC
// ACM plus JTAG composite; the port moves the CDC data FIFOs and knows the host by its start-of-frame packets.
module urt.driver.esp32.usb;

import urt.driver.usb;
import urt.driver.usb_core;
import urt.mem.pagepool : Page, page_free;
import urt.time : MonoTime, getTime, msecs;

nothrow @nogc:

version (ESP32_S3)       version = UsbSerialJtag;
else version (ESP32_S31) version = UsbSerialJtag;
else version (ESP32_C3)  version = UsbSerialJtag;
else version (ESP32_C5)  version = UsbSerialJtag;
else version (ESP32_C6)  version = UsbSerialJtag;
else version (ESP32_H2)  version = UsbSerialJtag;
else version (ESP32_P4)  version = UsbSerialJtag;
else version (Espressif) {}
else version (unittest)
{
    version = UsbSerialJtag;
    version = UsjSim;
}

version (UsbSerialJtag)
{
    enum uint num_usb = 1;
    enum bool usb_host_ports = false, usb_gadget_ports = false;
}
else
    enum uint num_usb = 0;

version (UsbSerialJtag):


package(urt.driver):

UsbPortInfo usb_hw_port_info(ubyte port)
    => UsbPortInfo("jtag", &function_, UsbSpeed.full, false, true, false, false, 0, size_t.sizeof);

void usb_hw_set_ready_callback(UsbReadyCallback cb)
{
    _ready = cb;
}

bool usb_hw_open(ubyte port, ref const UsbConfig cfg, UsbEventCallback cb, void* context)
{
    if (!urt_usj_open())
        return false;
    _core = Core.init;
    _core.open(port, UsbRole.device, cb, context);
    return true;
}

void usb_hw_close(ubyte port)
{
    _core.close();
    urt_usj_close();
    reset_link();
    _present = false;
}

UsbRole usb_hw_role(ubyte port)
    => _core.role;

bool usb_hw_service(ubyte port, size_t budget)
{
    immutable uint causes = urt_usj_take_causes();
    if (!_present)
    {
        if (causes & cause_sof)
            host_arrived();
    }
    else if (getTime() >= _probe_at)
        probe();
    if (_present && (causes & cause_bus_reset))
    {
        reset_link();
        _core.on_bus_reset();
        configure();
    }
    tx_pump();
    rx_pump();
    return _core.service(budget);
}

bool usb_hw_next_wakeup(ubyte port, out MonoTime when)
{
    when = _probe_at;
    return _present;
}

bool usb_hw_device_start(ubyte port, const(UsbIdentity)* identity)
{
    urt_usj_attach(true);
    _core.device_start(null);
    configure();
    return true;
}

void usb_hw_device_stop(ubyte port)
{
    _core.device_stop();
    urt_usj_attach(false);
}

bool usb_hw_setup_reply(UsbPeer peer, Page* data, bool stall)
{
    if (data)
        page_free(data);
    return false;
}

const(ubyte)[] usb_hw_device_descriptor(UsbPeer peer)
    => null;

const(ubyte)[] usb_hw_config_descriptor(UsbPeer peer)
    => null;

const(char)[] usb_hw_peer_string(UsbPeer peer, UsbPeerString which)
    => null;

const(ubyte)[] usb_hw_peer_path(UsbPeer peer)
    => null;

UsbSpeed usb_hw_peer_speed(UsbPeer peer)
    => UsbSpeed.full;

bool usb_hw_set_configuration(UsbPeer peer, ubyte value)
    => false;

bool usb_hw_claim_interface(UsbPeer peer, ubyte interface_, ubyte alt)
    => false;

void usb_hw_release_interface(UsbPeer peer, ubyte interface_)
{
    _core.release_interface(peer, interface_);
    forget_sent();
}

bool usb_hw_submit(UsbPeer peer, ref UsbTransfer xfer)
    => _core.submit(peer, xfer);

void usb_hw_cancel(UsbPeer peer, ref UsbTransfer xfer)
{
    if (_core.cancel_data(peer, &xfer))
    {
        forget_sent();
        ring();
    }
}


private:

alias Core = UsbPortCore!JtagHw;

enum : uint
{
    cause_sof       = 1,
    cause_in_empty  = 2,
    cause_out_recv  = 4,
    cause_bus_reset = 8,
}

enum ubyte ep_in = 0x81, ep_out = 0x01;
enum ushort max_packet = 64;
enum probe_interval = 100.msecs;

// The CDC half of what the silicon presents as 303A:1001; interface 2 is JTAG's.
enum ubyte data_interface = 1;
static immutable UsbAcmFunction function_ = UsbAcmFunction(data_interface, ep_in, ep_out);

__gshared Core _core;
__gshared UsbReadyCallback _ready;
__gshared UsbTransfer* _sent;   // the transfer whose packet sits in the IN FIFO
__gshared MonoTime _probe_at;
__gshared ushort _sent_len;
__gshared ushort _frame;
__gshared bool _present;
__gshared bool _tx_busy;        // a packet of ours sits in the IN FIFO
__gshared bool _last_full;      // the last packet filled the endpoint, so going idle ends the transfer with an empty one

struct JtagHw
{
static nothrow @nogc:
    enum bool host = false, gadget = false;
    enum ubyte endpoints = 1;
    enum ubyte interface_ = data_interface;     // of its bulk pairs, which have no descriptors to open them from

    void kick(ubyte port, ubyte slot, ubyte endpoint)
    {
        ring();
    }
}

void ring()
{
    if (_ready)
        _ready();
}

extern(C) void urt_usj_ready()
{
    ring();
}

void host_arrived()
{
    _present = true;
    _frame = cast(ushort)urt_usj_frame();
    _probe_at = getTime() + probe_interval;
    _core.on_host_present();
    configure();
}

// Frames stop when the host goes, and when it suspends the bus.
void probe()
{
    immutable ushort frame = cast(ushort)urt_usj_frame();
    if (frame != _frame)
    {
        _frame = frame;
        _probe_at = getTime() + probe_interval;
        return;
    }
    _present = false;
    reset_link();
    _core.on_host_gone();
    urt_usj_irq_enable(cause_sof);
}

// The silicon takes SET_CONFIGURATION itself, so a host that is sending frames is taken to have configured it.
void configure()
{
    if (_present && _core.started)
        _core.on_configured(1);
}

void reset_link()
{
    _sent = null;
    _tx_busy = false;
    _last_full = false;
}

// The packet in the FIFO still goes out, but no longer counts toward a transfer.
void forget_sent()
{
    UsbEndpoint* ep = _core.endpoint_at(0, ep_in);
    if (!ep || ep.head !is _sent)
        _sent = null;
}

void tx_pump()
{
    if (!_present)
        return;
    if (!urt_usj_writable())
    {
        urt_usj_irq_enable(cause_in_empty);
        return;
    }
    if (_tx_busy)
    {
        _tx_busy = false;
        retire_sent();
    }
    ubyte[max_packet] buf = void;
    const(ubyte)[] packet;
    UsbEndpoint* ep = _core.endpoint_at(0, ep_in);
    UsbTransfer* x = ep ? ep.head : null;
    if (!x || !ep.progress) // the console waits for a transfer that has begun, and for the empty packet that ends it
    {
        packet = buf[0 .. urt_usj_stdio_take(buf.ptr, max_packet)];
        if (packet.length)
            x = null;
        else if (!x && !_last_full)
            return;
    }
    if (x)
    {
        packet = x.page ? (cast(const(ubyte)[])x.page.data)[ep.progress .. $] : null;
        if (packet.length > max_packet)
            packet = packet[0 .. max_packet];
    }
    immutable uint written = urt_usj_write(packet.ptr, cast(uint)packet.length);
    urt_usj_flush();
    _tx_busy = true;
    _last_full = written == max_packet;
    _sent = x;
    _sent_len = cast(ushort)written;
    urt_usj_irq_enable(cause_in_empty);
}

void retire_sent()
{
    UsbEndpoint* ep = _core.endpoint_at(0, ep_in);
    if (_sent && ep && ep.head is _sent)
    {
        ep.progress += _sent_len;
        // one that asked to end on a zero-length packet stays at the head after a full one, and sends it next
        if (ep.progress >= (_sent.page ? _sent.page.length : 0) && (_sent_len < max_packet || !_sent.zero_packet))
            _core.ep_done(ep, UsbTransfer.Status.complete);
    }
    _sent = null;
}

// A packet short of the endpoint's size ends the transfer, as does a full page.
void rx_pump()
{
    UsbEndpoint* ep = _core.endpoint_at(0, ep_out);
    while (_present && ep && ep.head && urt_usj_readable())
    {
        UsbTransfer* x = ep.head;
        ubyte[] room = x.page ? (cast(ubyte[])x.page.data)[ep.progress .. $] : null;
        immutable uint n = urt_usj_read(room.ptr, cast(uint)(room.length < max_packet ? room.length : max_packet));
        ep.progress += n;
        if (n < max_packet || n == room.length)
        {
            if (x.page)
                x.page.length = ep.progress;
            _core.ep_done(ep, UsbTransfer.Status.complete);
        }
    }
}

version (UsjSim)
{
    // An IN FIFO that logs what is flushed from it, for a host that is always there.
    struct SimFifo
    {
        ubyte[8] length;
        char[8] first;
        uint packets;
        uint stdio;
        uint causes;
        ushort frame;
    }

    __gshared SimFifo _sim;

    extern(C) nothrow @nogc
    {
        int urt_usj_open() => 1;
        void urt_usj_close() {}
        void urt_usj_irq_enable(uint) {}
        uint urt_usj_read(ubyte*, uint) => 0;
        void urt_usj_flush() {}
        bool urt_usj_writable() => true;
        bool urt_usj_readable() => false;
        uint urt_usj_frame() => ++_sim.frame;
        void urt_usj_attach(bool) {}

        uint urt_usj_take_causes()
        {
            uint causes = _sim.causes;
            _sim.causes = 0;
            return causes;
        }

        uint urt_usj_write(const(ubyte)* buf, uint len)
        {
            _sim.first[_sim.packets] = len ? *buf : '-';
            _sim.length[_sim.packets++] = cast(ubyte)len;
            return len;
        }

        uint urt_usj_stdio_take(ubyte* buf, uint max)
        {
            uint n = _sim.stdio < max ? _sim.stdio : max;
            buf[0 .. n] = 'c';
            _sim.stdio -= n;
            return n;
        }
    }
}
else
extern(C) nothrow @nogc
{
    int urt_usj_open();
    void urt_usj_close();
    uint urt_usj_take_causes();
    void urt_usj_irq_enable(uint causes);
    uint urt_usj_read(ubyte* buf, uint len);
    uint urt_usj_write(const(ubyte)* buf, uint len);
    void urt_usj_flush();
    bool urt_usj_writable();
    bool urt_usj_readable();
    uint urt_usj_frame();
    void urt_usj_attach(bool attach);
    uint urt_usj_stdio_take(ubyte* buf, uint max);
}


version (UsjSim)
unittest
{
    import urt.mem.pagepool : page_alloc;

    __gshared UsbPeer peer;
    __gshared uint finished;
    static void on_event(void*, UsbEvent event, ref const UsbEventInfo info) nothrow @nogc
    {
        if (event == UsbEvent.configured)
            peer = info.peer;
    }
    static void done(ref UsbTransfer x) nothrow @nogc
    {
        assert(x.status == UsbTransfer.Status.complete);
        ++finished;
    }
    static void step(uint packets, char first, uint length, uint completed) nothrow @nogc
    {
        usb_hw_service(0, size_t.max);
        assert(_sim.packets == packets && finished == completed);
        assert(_sim.first[packets - 1] == first && _sim.length[packets - 1] == length);
    }

    UsbConfig cfg;
    assert(usb_hw_open(0, cfg, &on_event, null) && usb_hw_device_start(0, null));
    _sim.causes = cause_sof;
    usb_hw_service(0, size_t.max);

    UsbTransfer a, b;
    a.endpoint = b.endpoint = ep_in;
    a.callback = b.callback = &done;
    a.zero_packet = true;
    a.page = page_alloc(max_packet);
    b.page = page_alloc(100);
    (cast(ubyte[])a.page.data)[] = 'a';
    (cast(ubyte[])b.page.data)[] = 'b';

    // the empty packet that ends a full transfer goes before the console, and the transfer completes after it
    assert(usb_hw_submit(peer, a) && usb_hw_submit(peer, b));
    step(1, 'a', 64, 0);
    _sim.stdio = 7;
    step(2, '-', 0, 0);
    step(3, 'c', 7, 1);
    // the console does not split a transfer either
    step(4, 'b', 64, 1);
    _sim.stdio = 5;
    step(5, 'b', 36, 1);
    step(6, 'c', 5, 2);
    step(6, 'c', 5, 2);

    // a full last packet with nothing after it is ended when the port goes idle
    _sim.packets = 0;
    a.zero_packet = false;
    assert(usb_hw_submit(peer, a));
    step(1, 'a', 64, 2);
    step(2, '-', 0, 3);
    step(2, '-', 0, 3);

    usb_hw_close(0);
    page_free(a.page);
    page_free(b.page);
}
