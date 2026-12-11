// xHCI host controller: one root-attached device, enumerated by the core. Payloads cross a bounce buffer.
module urt.driver.xhci;

version (MT7621)
    version = Xhci;
else version (IPQ4018)
    version = Xhci;
else version (BareMetal) {}
else version (unittest)
    version = Xhci;

version (Xhci):

import core.volatile : volatileLoad;

import urt.driver.gpio;
import urt.driver.irq : has_per_irq_control, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.usb;
import urt.driver.usb_core;
import urt.mem.alloc : alloc, free, MemFlags;
import urt.mem.page : Page;
import urt.time : Duration, MonoTime, getTime, msecs, seconds;

version (MT7621)
    import platform = urt.driver.mt7621.usb;
else version (IPQ4018)
    import platform = urt.driver.ipq4018.usb;
else
    import platform = urt.driver.xhci_sim;

nothrow @nogc:


enum uint num_usb = 1;
enum bool usb_host_ports = true, usb_gadget_ports = false;

UsbPortInfo usb_hw_port_info(ubyte port)
    => UsbPortInfo(name: "usb", max_speed: platform.xhci_max_speed, host: true, phy: 0, dma_alignment: 1);

void usb_hw_set_ready_callback(UsbReadyCallback cb)
{
    _ready = cb;
}

bool usb_hw_open(ubyte port, ref const UsbConfig cfg, UsbEventCallback cb, void* context)
{
    if (!stop() || !platform.xhci_start())
        return false;
    next_step(Step.halt, 500);
    while (!advance()) {}
    if (_failed)
    {
        if (stop())
            platform.xhci_stop();
        return false;
    }
    _vbus_gpio = cfg.vbus_enable_gpio;
    static if (num_gpio > 0)
        if (_vbus_gpio >= 0)
            gpio_output_init(_vbus_gpio, true);
    _core.open(port, UsbRole.host, cb, context);
    static if (has_per_irq_control)
    {
        irq_handler_set(platform.xhci_irq, &isr);
        irq_line_enable(platform.xhci_irq);
    }
    if (_ready)
        _ready();
    return true;
}

void usb_hw_close(ubyte port)
{
    static if (has_per_irq_control)
    {
        irq_line_disable(platform.xhci_irq);
        irq_handler_set(platform.xhci_irq, null);
    }
    device_gone();
    _core.close();
    static if (num_gpio > 0)
        if (_vbus_gpio >= 0)
            gpio_output_set(_vbus_gpio, false);
    if (stop())
        platform.xhci_stop();
}

UsbRole usb_hw_role(ubyte port)
    => _core.role;

bool usb_hw_service(ubyte port, size_t budget)
{
    if (_mem)
        drain(0);
    if (_failed)
    {
        _ports_dirty = false;
        if (_root)
            drop_device();
        if (_failed && _core.role == UsbRole.host && getTime() >= _retry_at)
            if (!advance())
                _retry_at = getTime() + 1.msecs;
        return _core.service(budget) || _ports_dirty;
    }
    if (_ports_dirty)
    {
        _ports_dirty = false;
        for (ubyte n = 0; _op && !_failed && n < _num_ports; ++n) // a callback may close the port
            port_changed(n);
    }
    foreach (ubyte dci; 1 .. 32)
        if (_eps[dci].state == EpState.halted && !_failed)
            recover(dci);
    return _core.service(budget) || _ports_dirty;
}

bool usb_hw_next_wakeup(ubyte port, out MonoTime when)
{
    if (!_failed || _core.role != UsbRole.host)
        return _core.next_wakeup(when);
    when = _retry_at;
    return true;
}

bool usb_hw_device_start(ubyte port, const(UsbIdentity)* identity)
    => false;

void usb_hw_device_stop(ubyte port) {}

bool usb_hw_setup_reply(UsbPeer peer, Page* data, bool stall)
    => false;

const(ubyte)[] usb_hw_device_descriptor(UsbPeer peer)
    => _core.device_descriptor(peer);

const(ubyte)[] usb_hw_config_descriptor(UsbPeer peer)
    => _core.config_descriptor(peer);

const(char)[] usb_hw_peer_string(UsbPeer peer, UsbPeerString which)
    => _core.peer_string(peer, which);

const(ubyte)[] usb_hw_peer_path(UsbPeer peer)
    => _core.peer(peer) ? (&_root)[0 .. 1] : null;

UsbSpeed usb_hw_peer_speed(UsbPeer peer)
    => _core.peer(peer) ? _speed : UsbSpeed.full;

bool usb_hw_set_configuration(UsbPeer peer, ubyte value)
    => _core.set_configuration(peer, value);

bool usb_hw_claim_interface(UsbPeer peer, ubyte interface_, ubyte alt)
    => _core.claim_interface(peer, interface_, alt);

void usb_hw_release_interface(UsbPeer peer, ubyte interface_)
{
    _core.release_interface(peer, interface_);
}

bool usb_hw_submit(UsbPeer peer, ref UsbTransfer xfer)
    => _core.submit(peer, xfer);

void usb_hw_cancel(UsbPeer peer, ref UsbTransfer xfer)
{
    if (xfer.endpoint == 0)
    {
        if (_ctl_head is &xfer)
            quiesce(1);
        if (_ctl_head is &xfer)
        {
            ctl_pop();
            _core.cancel(&xfer);
        }
        for (UsbTransfer* t = _ctl_head; t && t.next; t = t.next)
        {
            if (t.next !is &xfer)
                continue;
            t.next = xfer.next;
            if (_ctl_tail is &xfer)
                _ctl_tail = t;
            _core.cancel(&xfer);
            break;
        }
        return ctl_start();
    }
    ubyte dci = dci_of(xfer.endpoint);
    UsbEndpoint* ep = _core.endpoint(peer, xfer.endpoint);
    if (ep && ep.head is &xfer)
        quiesce(dci);
    _core.cancel_data(peer, &xfer);
    data_start(dci, ep);
}


private:

alias Core = UsbPortCore!XhciHw;

struct XhciHw
{
nothrow @nogc:
    enum bool host = true, gadget = false;
    enum ubyte endpoints = 15;

    static void bus_reset(ubyte port)
    {
        if (_root == 0)
            return;
        uint* sc = portsc(cast(ubyte)(_root - 1));
        wr(sc, (rd(sc) & portsc_keep) | portsc_pr);
    }

    static void control(ubyte port, ubyte address, ushort max_packet, UsbTransfer* xfer)
    {
        if (!_slot || _failed)
            return _core.complete(xfer, UsbTransfer.Status.gone);
        if (xfer.setup.request_type == 0 && xfer.setup.request == UsbRequest.set_address)
            return _core.complete(xfer, set_address(max_packet) ? UsbTransfer.Status.complete : UsbTransfer.Status.error);
        xfer.next = null;
        if (_ctl_tail)
            _ctl_tail.next = xfer;
        else
            _ctl_head = xfer;
        _ctl_tail = xfer;
        if (_ctl_head is xfer)
            ctl_start();
    }

    static void kick(ubyte port, ubyte slot, ubyte address)
    {
        ubyte dci = dci_of(address);
        UsbEndpoint* ep = _core.endpoint_at(slot, address);
        if (!ep_hw(dci) && !add_endpoint(dci, ep))
        {
            while (ep.head)
                _core.ep_done(ep, UsbTransfer.Status.error);
            return;
        }
        data_start(dci, ep);
    }

    static void ep_close(ubyte port, ubyte address)
    {
        ubyte dci = dci_of(address);
        if (!ep_hw(dci))
            return;
        quiesce(dci);
        if (configure(0, 1u << dci))
            ep_free(dci);
        else
            fail();
    }
}

enum EpState : ubyte
{
    idle,
    busy,
    halted,
    stopping,   // a quiesce is draining events: nothing starts, and a finished TD leaves the state alone
}

// A transfer ring and the bounce buffer its one in-flight TD moves through, in one block that crosses no 64K boundary.
struct EpHw
{
    enum size_t ring_trbs = 8;
    enum size_t bounce_bytes = block_bytes - ring_trbs * 16;
    enum size_t block_bytes = 2048;

    uint[4][ring_trbs]* ring;
    uint last_trb;
    ushort chunk;
    ubyte enqueue;
    bool cycle;
    bool zero_sent;
    EpState state;

    ubyte* bounce() nothrow @nogc
        => cast(ubyte*)ring + ring_trbs * 16;
}

enum : uint
{
    cap_hcsparams1  = 0x04,
    cap_hcsparams2  = 0x08,
    cap_hccparams1  = 0x10,
    cap_dboff       = 0x14,
    cap_rtsoff      = 0x18,

    op_usbcmd       = 0x00,
    op_usbsts       = 0x04,
    op_pagesize     = 0x08,
    op_crcr         = 0x18,
    op_dcbaap       = 0x30,
    op_config       = 0x38,
    op_portsc       = 0x400,

    rt_iman         = 0x20,
    rt_erstsz       = 0x28,
    rt_erstba       = 0x30,
    rt_erdp         = 0x38,

    cmd_run         = 1 << 0,
    cmd_reset       = 1 << 1,
    cmd_inte        = 1 << 2,
    sts_halted      = 1 << 0,
    sts_eint        = 1 << 3,
    sts_not_ready   = 1 << 11,
    iman_pending    = 1 << 0,
    iman_enable     = 1 << 1,
    erdp_busy       = 1 << 3,

    portsc_ccs      = 1 << 0,
    portsc_ped      = 1 << 1,
    portsc_pr       = 1 << 4,
    portsc_pp       = 1 << 9,
    portsc_csc      = 1 << 17,
    portsc_prc      = 1 << 21,
    portsc_changes  = 0x7F << 17,
    portsc_keep     = portsc_pp | 3 << 14 | 7 << 25,

    trb_cycle       = 1 << 0,
    trb_toggle      = 1 << 1,
    trb_isp         = 1 << 2,
    trb_ioc         = 1 << 5,
    trb_idt         = 1 << 6,
    trb_bsr         = 1 << 9,
    trb_dir_in      = 1 << 16,
}

enum TrbType : uint
{
    normal = 1,
    setup,
    data,
    status,
    link = 6,
    enable_slot = 9,
    disable_slot,
    address_device,
    configure_endpoint,
    evaluate_context,
    reset_endpoint,
    stop_endpoint,
    set_dequeue,
    transfer_event = 32,
    command_event,
    port_event,
}

enum : ubyte
{
    cc_success = 1,
    cc_stall = 6,
    cc_short = 13,
    cc_stopped = 26,
    cc_stopped_invalid = 27,
    cc_stopped_short = 28,
}

enum uint ep_halted = 2;

enum size_t page_bytes = 4096;
enum size_t command_trbs = 16;
enum size_t event_trbs = 64;
enum size_t max_scratch = 64;

enum : size_t
{
    at_dcbaa    = 0x000,
    at_erst     = 0x100,
    at_scratch  = 0x200,
    at_commands = 0x400,
    at_events   = 0x800,
    at_input    = page_bytes,
    at_device   = page_bytes * 2,
    at_pages    = page_bytes * 3,
}

// How far a restart has got.
enum Step : ubyte
{
    halt,
    halting,
    resetting,
    starting,
}

enum Duration retry_interval = 5.seconds;

__gshared Core _core;
__gshared UsbReadyCallback _ready;
__gshared UsbTransfer* _ctl_head;
__gshared UsbTransfer* _ctl_tail;
__gshared EpHw[32] _eps;
__gshared ubyte* _mem;
__gshared size_t _op;
__gshared size_t _rt;
__gshared size_t _db;
__gshared size_t _mem_bytes;
__gshared uint _event_at;
__gshared uint _command_at;
__gshared uint _configured;         // DCIs with an endpoint context
__gshared uint _done_trb;
__gshared ubyte _ctx_shift;         // 5 or 6: contexts are 32 or 64 bytes
__gshared ubyte _num_ports;
__gshared ubyte _root;              // the device's root port, from 1
__gshared ubyte _slot;
__gshared ubyte _done_cc;
__gshared ubyte _done_slot;
__gshared byte _vbus_gpio;
__gshared UsbSpeed _speed;
__gshared bool _event_cycle;
__gshared bool _command_cycle;
__gshared bool _ports_dirty;
__gshared bool _failed;
__gshared Step _step;
__gshared MonoTime _retry_at;       // while failed, when service has something to do
__gshared MonoTime _step_until;


uint rd(const(uint)* r)
    => volatileLoad(cast(uint*)r);

alias wr = platform.xhci_write;

uint* cap(uint offset)
    => cast(uint*)(platform.xhci_base + offset);

uint* op(uint offset)
    => cast(uint*)(_op + offset);

uint* rt(uint offset)
    => cast(uint*)(_rt + offset);

uint* portsc(ubyte n)
    => op(op_portsc + n * 0x10);

void wr64(uint* r, uint v)
{
    wr(r, v);
    wr(r + 1, 0);
}

uint phys(const(void)* p)
    => cast(uint)platform.dma_phys(p);

uint[4]* trbs(size_t at)
    => cast(uint[4]*)(_mem + at);

uint* context(size_t at, uint index)
    => cast(uint*)(_mem + at + (index << _ctx_shift));

EpHw* ep_hw(ubyte dci)
    => _eps[dci].ring ? &_eps[dci] : null;

ubyte dci_of(ubyte address)
    => cast(ubyte)((address & 0x0F) * 2 + (address >> 7));

bool wait(scope bool delegate() nothrow @nogc done, uint ms)
{
    MonoTime until = getTime() + ms.msecs;
    while (!done())
        if (getTime() > until)
            return done();
    return true;
}

// Runs in interrupt context.
void isr(uint)
{
    wr(op(op_usbsts), sts_eint);
    wr(rt(rt_iman), iman_pending | iman_enable);
    if (_ready)
        _ready();
}

// Takes the controller from any state to running a step at a time, for a caller that cannot wait on it. False while
// there is more to do; after that _failed says how it went.
bool advance()
{
    bool late = getTime() >= _step_until;
    final switch (_step)
    {
        case Step.halt:
            _op = platform.xhci_base + (rd(cap(0)) & 0xFF);
            _rt = platform.xhci_base + (rd(cap(cap_rtsoff)) & ~0x1Fu);
            _db = platform.xhci_base + (rd(cap(cap_dboff)) & ~3u);
            if (!ready())
                break;
            wr(op(op_usbcmd), 0);
            return next_step(Step.halting, 20);

        case Step.halting:
            if (!(rd(op(op_usbsts)) & sts_halted))
                break;
            release_memory();
            wr(op(op_usbcmd), cmd_reset);
            return next_step(Step.resetting, 500);

        case Step.resetting:
            if (!ready())
                break;
            if (!set_up())
            {
                late = true;
                break;
            }
            wr(op(op_usbcmd), cmd_run | cmd_inte);
            return next_step(Step.starting, 20);

        case Step.starting:
            if (rd(op(op_usbsts)) & sts_halted)
                break;
            foreach (ubyte n; 0 .. _num_ports)
                wr(portsc(n), (rd(portsc(n)) & portsc_keep) | portsc_pp);
            _step = Step.halt;
            _failed = false;
            _ports_dirty = true;
            return true;
    }
    if (!late)
        return false;
    _step = Step.halt;
    _failed = true;
    _retry_at = getTime() + retry_interval;
    return true;
}

// A controller in reset takes no writes.
bool ready()
    => !(rd(op(op_usbcmd)) & cmd_reset) && !(rd(op(op_usbsts)) & sts_not_ready);

bool next_step(Step step, uint ms)
{
    _step = step;
    _step_until = getTime() + ms.msecs;
    return false;
}

bool set_up()
{
    uint hcs2 = rd(cap(cap_hcsparams2));
    uint scratch = (hcs2 >> 21 & 0x1F) << 5 | hcs2 >> 27;
    if (!(rd(op(op_pagesize)) & 1) || scratch > max_scratch)
        return false;
    _ctx_shift = rd(cap(cap_hccparams1)) & 4 ? 6 : 5;
    _num_ports = cast(ubyte)(rd(cap(cap_hcsparams1)) >> 24);

    size_t bytes = _mem_bytes = at_pages + scratch * page_bytes;
    _mem = cast(ubyte*)alloc(bytes, page_bytes, MemFlags.dma).ptr;
    if (!_mem)
        return false;
    _mem[0 .. bytes] = 0;

    ulong* dcbaa = cast(ulong*)(_mem + at_dcbaa);
    if (scratch)
    {
        ulong* list = cast(ulong*)(_mem + at_scratch);
        foreach (i; 0 .. scratch)
            list[i] = phys(_mem + at_pages + i * page_bytes);
        dcbaa[0] = phys(list);
    }
    dcbaa[1] = phys(_mem + at_device);
    wr(op(op_config), 1);
    wr64(op(op_dcbaap), phys(dcbaa));

    _command_at = 0;
    _command_cycle = true;
    wr64(op(op_crcr), phys(trbs(at_commands)) | trb_cycle);

    uint* erst = cast(uint*)(_mem + at_erst);
    erst[0] = phys(trbs(at_events));
    erst[2] = event_trbs;
    _event_at = 0;
    _event_cycle = true;
    wr(rt(rt_erstsz), 1);
    wr64(rt(rt_erdp), phys(trbs(at_events)));
    wr64(rt(rt_erstba), phys(erst));
    wr(rt(rt_iman), iman_pending | iman_enable);
    return true;
}

// False while a controller that holds our memory has not halted: it may still write there, so all of it stays put.
bool stop()
{
    if (_mem)
    {
        wr(op(op_usbcmd), 0);
        if (!wait(() => (rd(op(op_usbsts)) & sts_halted) != 0, 20))
            return false;
        release_memory();
    }
    _op = 0;
    _step = Step.halt;
    return true;
}

void release_memory()
{
    release_slot();
    if (_mem)
        free(_mem[0 .. _mem_bytes]);
    _mem = null;
}

// A controller that will not take a command is out of use until it has halted, and keeps its memory until then.
// The device may be what it hung on, so the restart waits rather than have that device stall the caller over and over.
void fail()
{
    if (_failed)
        return;
    _failed = true;
    _retry_at = getTime() + retry_interval;
    if (_ready)
        _ready();
}

void port_changed(ubyte n)
{
    uint sc = rd(portsc(n));
    if (!(sc & portsc_changes))
    {
        if (!_root && (sc & portsc_ccs))
            connect(n, sc);
        return;
    }
    wr(portsc(n), (sc & portsc_keep) | (sc & portsc_changes));
    bool here = (sc & portsc_ccs) != 0;
    if (_root == n + 1)
    {
        bool steady = here && !(sc & portsc_csc);
        if (steady && (!(sc & portsc_prc) || _slot))
            return;
        if (steady && (sc & portsc_ped) && enable_slot(sc))
            return _core.on_reset_done(_speed);
        if (steady)
            fail(); // still connected, it gets another try after the restart
        if (sc & portsc_csc)
            _ports_dirty = true;
        return drop_device();
    }
    if (!_root && here && (sc & portsc_csc))
        connect(n, sc);
}

void drop_device()
{
    device_gone();
    _core.on_disconnect();
    _core.deliver();
}

void connect(ubyte n, uint sc)
{
    _root = cast(ubyte)(n + 1);
    _core.on_connect(speed_of(sc));
}

UsbSpeed speed_of(uint sc)
{
    switch (sc >> 10 & 0xF)
    {
        case 2:  return UsbSpeed.low;
        case 3:  return UsbSpeed.high;
        case 4:  return UsbSpeed.super_;
        default: return UsbSpeed.full;
    }
}

uint speed_id(UsbSpeed s)
    => s == UsbSpeed.low ? 2 : s == UsbSpeed.full ? 1 : s == UsbSpeed.high ? 3 : 4;

void device_gone()
{
    if (_slot)
    {
        if (command(0, TrbType.disable_slot << 10 | _slot << 24))
            release_slot();
        else
            fail();
    }
    _root = 0;
    while (_ctl_head)
    {
        UsbTransfer* x = _ctl_head;
        ctl_pop();
        _core.complete(x, UsbTransfer.Status.gone);
    }
}

void release_slot()
{
    foreach (ubyte dci; 1 .. 32)
        ep_free(dci);
    _slot = 0;
    _configured = 0;
}

void slot_context(uint entries)
{
    uint* slot = context(at_input, 1);
    slot[0 .. 8] = 0;
    slot[0] = speed_id(_speed) << 20 | entries << 27;
    slot[1] = _root << 16;
}

void ep0_context(ushort max_packet)
{
    uint* ep0 = context(at_input, 2);
    EpHw* e = &_eps[1];
    ep0[0 .. 8] = 0;
    ep0[1] = 3 << 1 | 4 << 3 | (_speed == UsbSpeed.super_ ? 512 : _speed == UsbSpeed.low ? 8 : _speed == UsbSpeed.full ? max_packet : 64) << 16;
    ep0[2] = phys(&(*e.ring)[e.enqueue]) | (e.cycle ? 1 : 0);
    ep0[4] = 8;
}

bool enable_slot(uint sc)
{
    _speed = speed_of(sc);
    if (!command(0, TrbType.enable_slot << 10) || _done_slot != 1)
        return false;
    _slot = 1;
    if (!ep_alloc(1))
        return false;
    (cast(uint*)(_mem + at_device))[0 .. 32 << _ctx_shift >> 2] = 0;
    uint* ctl = context(at_input, 0);
    ctl[0] = 0;
    ctl[1] = 3;
    slot_context(1);
    ep0_context(64);
    return command(phys(_mem + at_input), TrbType.address_device << 10 | trb_bsr | _slot << 24);
}

bool set_address(ushort max_packet)
{
    uint* ctl = context(at_input, 0);
    if (_speed == UsbSpeed.full && max_packet != 64)
    {
        ctl[0] = 0;
        ctl[1] = 2;
        ep0_context(max_packet);
        if (!command(phys(_mem + at_input), TrbType.evaluate_context << 10 | _slot << 24))
            return false;
    }
    ctl[0] = 0;
    ctl[1] = 3;
    slot_context(1);
    ep0_context(max_packet);
    return command(phys(_mem + at_input), TrbType.address_device << 10 | _slot << 24);
}

uint highest_dci(uint mask)
{
    uint n = 1;
    foreach (i; 2 .. 32)
        if (mask & 1u << i)
            n = i;
    return n;
}

bool configure(uint add, uint drop)
{
    if (!_slot)
        return false;
    uint after = (_configured | add) & ~drop;
    uint* ctl = context(at_input, 0);
    ctl[0] = drop;
    ctl[1] = add | 1;
    slot_context(highest_dci(after));
    if (!command(phys(_mem + at_input), TrbType.configure_endpoint << 10 | _slot << 24))
        return false;
    _configured = after;
    return true;
}

bool add_endpoint(ubyte dci, UsbEndpoint* ep)
{
    if (!_slot || !ep.max_packet || !ep_alloc(dci))
        return false;
    uint type = ep.type | (dci & 1 ? 4 : 0);
    uint interval = 0;
    if (ep.type == UsbTransferType.interrupt)
    {
        // bInterval: 2^(n-1) microframes at high speed and above, frames below
        if (_speed >= UsbSpeed.high)
            interval = ep.interval ? ep.interval - 1 : 0;
        else
            for (interval = 3; interval < 10 && (8u << (interval - 2)) <= ep.interval * 8u; ++interval) {}
        if (interval > 15)
            interval = 15;
    }
    uint* c = context(at_input, dci + 1);
    c[0 .. 8] = 0;
    c[0] = interval << 16;
    c[1] = (ep.type == UsbTransferType.isochronous ? 0 : 3 << 1) | type << 3 | ep.max_packet << 16;
    c[2] = phys(_eps[dci].ring) | 1;
    c[4] = ep.max_packet | (ep.type == UsbTransferType.interrupt ? ep.max_packet << 16 : 0);
    // MediaTek's scheduler wants a periodic endpoint's packet budget; one packet at offset 0 serves a lone device.
    static if (platform.xhci_mtk)
        c[5] = ep.type == UsbTransferType.interrupt ? 1 | (_speed == UsbSpeed.super_ ? 1 << 11 : 0) : 0;
    if (configure(1u << dci, 0))
        return true;
    if (!_failed)
        ep_free(dci);
    return false;
}

bool ep_alloc(ubyte dci)
{
    void[] block = alloc(EpHw.block_bytes, EpHw.block_bytes, MemFlags.dma);
    if (!block)
        return false;
    (cast(ubyte[])block)[] = 0;
    EpHw* e = &_eps[dci];
    *e = EpHw.init;
    e.ring = cast(uint[4][EpHw.ring_trbs]*)block.ptr;
    e.cycle = true;
    return true;
}

void ep_free(ubyte dci)
{
    if (!_eps[dci].ring)
        return;
    free((cast(void*)_eps[dci].ring)[0 .. EpHw.block_bytes]);
    _eps[dci] = EpHw.init;
}

void quiesce(ubyte dci)
{
    EpHw* e = ep_hw(dci);
    if (!e || !_slot || e.state == EpState.idle)
        return;
    bool busy = e.state == EpState.busy;
    e.state = EpState.stopping;
    if (busy)
        command(0, TrbType.stop_endpoint << 10 | dci << 16 | _slot << 24);
    if ((rd(context(at_device, dci)) & 7) == ep_halted)
        command(0, TrbType.reset_endpoint << 10 | dci << 16 | _slot << 24);
    if (!command(phys(&(*e.ring)[e.enqueue]) | (e.cycle ? 1 : 0), TrbType.set_dequeue << 10 | dci << 16 | _slot << 24))
        return fail();
    e.state = EpState.idle;
    e.zero_sent = false;
}

void recover(ubyte dci)
{
    quiesce(dci);
    if (dci == 1)
        ctl_start();
    else
        data_start(dci, _core.endpoint_at(0, cast(ubyte)(dci >> 1 | (dci & 1) << 7)));
}

uint push(EpHw* e, uint lo, uint hi, uint status, uint control)
{
    uint[4]* t = &(*e.ring)[e.enqueue];
    (*t)[0] = lo;
    (*t)[1] = hi;
    (*t)[2] = status;
    (*t)[3] = control | (e.cycle ? trb_cycle : 0);
    ++e.enqueue;
    return phys(t);
}

void reserve(EpHw* e, uint count)
{
    if (e.enqueue + count < EpHw.ring_trbs)
        return;
    push(e, phys(e.ring), 0, 0, TrbType.link << 10 | trb_toggle);
    e.enqueue = 0;
    e.cycle = !e.cycle;
}

void ring_doorbell(ubyte dci)
{
    EpHw* e = &_eps[dci];
    (*e.ring)[e.enqueue][3] = e.cycle ? 0 : trb_cycle;
    e.state = EpState.busy;
    platform.dma_barrier();
    wr(cast(uint*)(_db + _slot * 4), dci);
}

void ctl_pop()
{
    _ctl_head = _ctl_head.next;
    if (!_ctl_head)
        _ctl_tail = null;
}

void ctl_start()
{
    EpHw* e = ep_hw(1);
    UsbTransfer* x = _ctl_head;
    if (!x || !e || e.state != EpState.idle)
        return;
    uint length = x.setup.length;
    if (length > EpHw.bounce_bytes || (length && !x.page))
    {
        ctl_pop();
        _core.complete(x, UsbTransfer.Status.error);
        return ctl_start();
    }
    bool is_in = x.setup.is_in;
    if (length && !is_in)
    {
        if (x.page.length < length)
        {
            ctl_pop();
            _core.complete(x, UsbTransfer.Status.error);
            return ctl_start();
        }
        e.bounce[0 .. length] = cast(const(ubyte)[])x.page.data[0 .. length];
    }
    reserve(e, 3);
    ubyte[8] s = x.setup.to_bytes();
    uint lo = s[0] | s[1] << 8 | s[2] << 16 | s[3] << 24;
    uint hi = s[4] | s[5] << 8 | s[6] << 16 | s[7] << 24;
    push(e, lo, hi, 8, TrbType.setup << 10 | trb_idt | (length ? (is_in ? 3 : 2) << 16 : 0));
    e.chunk = cast(ushort)length;
    if (length)
        push(e, phys(e.bounce), 0, length, TrbType.data << 10 | trb_isp | (is_in ? trb_dir_in : 0));
    e.last_trb = push(e, 0, 0, 0, TrbType.status << 10 | trb_ioc | (length && is_in ? 0 : trb_dir_in));
    ring_doorbell(1);
}

void ctl_event(EpHw* e, uint trb, ubyte cc, uint residue)
{
    UsbTransfer* x = _ctl_head;
    if (!x)
        return;
    if (cc == cc_success || cc == cc_short)
    {
        if (trb != e.last_trb)
        {
            e.chunk -= residue; // a short data stage reports before the status stage
            return;
        }
        if (e.state == EpState.busy)
            e.state = EpState.idle;
        if (x.setup.is_in && x.page)
        {
            if (e.chunk < x.page.length)
                x.page.length = e.chunk;
            (cast(ubyte[])x.page.data)[] = e.bounce[0 .. x.page.length];
        }
    }
    else if (e.state == EpState.busy)
        e.state = EpState.halted;
    ctl_pop();
    _core.complete(x, cc == cc_success || cc == cc_short ? UsbTransfer.Status.complete : cc == cc_stall ? UsbTransfer.Status.stalled : UsbTransfer.Status.error);
    ctl_start();
}

void data_start(ubyte dci, UsbEndpoint* ep)
{
    EpHw* e = ep_hw(dci);
    if (!e || !ep || !ep.head || e.state != EpState.idle)
        return;
    Page* page = ep.head.page;
    size_t left = (page ? page.length : 0) - ep.progress;
    size_t most = EpHw.bounce_bytes - EpHw.bounce_bytes % ep.max_packet;
    if (left > most)
        left = most;
    if (!(dci & 1) && left)
        e.bounce[0 .. left] = cast(const(ubyte)[])page.data[ep.progress .. ep.progress + left];
    e.chunk = cast(ushort)left;
    reserve(e, 1);
    e.last_trb = push(e, phys(e.bounce), 0, cast(uint)left, TrbType.normal << 10 | trb_isp | trb_ioc);
    ring_doorbell(dci);
}

void data_event(ubyte dci, EpHw* e, uint trb, ubyte cc, uint residue)
{
    UsbEndpoint* ep = _core.endpoint_at(0, cast(ubyte)(dci >> 1 | (dci & 1) << 7));
    if (!ep || !ep.head || trb != e.last_trb)
        return;
    e.last_trb = 0;
    if (cc != cc_success && cc != cc_short)
    {
        if (e.state == EpState.busy)
            e.state = EpState.halted;
        e.zero_sent = false;
        return _core.ep_done(ep, cc == cc_stall ? UsbTransfer.Status.stalled : UsbTransfer.Status.error);
    }
    if (e.state == EpState.busy)
        e.state = EpState.idle;
    UsbTransfer* x = ep.head;
    size_t moved = e.chunk - residue;
    size_t total = x.page ? x.page.length : 0;
    if (dci & 1)
    {
        if (moved)
            (cast(ubyte[])x.page.data)[ep.progress .. ep.progress + moved] = e.bounce[0 .. moved];
        ep.progress += moved;
        if (moved == e.chunk && ep.progress < total)
            return data_start(dci, ep);
        if (x.page)
            x.page.length = ep.progress;
    }
    else
    {
        ep.progress += moved;
        if (ep.progress < total)
            return data_start(dci, ep);
        if (x.zero_packet && total && total % ep.max_packet == 0 && !e.zero_sent)
        {
            e.zero_sent = true;
            return data_start(dci, ep);
        }
        e.zero_sent = false;
    }
    _core.ep_done(ep, UsbTransfer.Status.complete);
    data_start(dci, ep);
}

bool drain(uint wait_trb)
{
    MonoTime until = getTime() + 100.msecs;
    bool found, deferred;
    uint taken;
    while (true)
    {
        uint[4]* ev = &trbs(at_events)[_event_at];
        uint control = rd(&(*ev)[3]);
        if ((control & trb_cycle) != (_event_cycle ? trb_cycle : 0))
        {
            if (!wait_trb || found)
                break;
            if (getTime() > until)
                return false;
            continue;
        }
        uint param = rd(&(*ev)[0]);
        uint status = rd(&(*ev)[2]);
        ubyte cc = cast(ubyte)(status >> 24);
        if (++_event_at == event_trbs)
        {
            _event_at = 0;
            _event_cycle = !_event_cycle;
        }
        wr64(rt(rt_erdp), phys(&trbs(at_events)[_event_at]));
        switch (control >> 10 & 0x3F)
        {
            case TrbType.command_event:
                if (param == wait_trb)
                {
                    _done_cc = cc;
                    _done_slot = cast(ubyte)(control >> 24);
                    found = true;
                }
                break;

            case TrbType.port_event:
                _ports_dirty = deferred = true;
                break;

            case TrbType.transfer_event:
                ubyte dci = control >> 16 & 0x1F;
                EpHw* e = ep_hw(dci);
                deferred = true;
                if (!e || cc == cc_stopped || cc == cc_stopped_invalid || cc == cc_stopped_short)
                    break;
                if (dci == 1)
                    ctl_event(e, param, cc, status & 0xFF_FFFF);
                else
                    data_event(dci, e, param, cc, status & 0xFF_FFFF);
                break;

            default:
                break;
        }
        if (!wait_trb && ++taken == event_trbs)
        {
            deferred = true;
            break;
        }
    }
    wr64(rt(rt_erdp), phys(&trbs(at_events)[_event_at]) | erdp_busy);
    if (deferred && (wait_trb || taken == event_trbs) && _ready)
        _ready();
    return true;
}

bool command(uint param, uint control)
{
    if (_failed)
        return false;
    uint[4]* ring = trbs(at_commands);
    if (_command_at == command_trbs - 1)
    {
        ring[_command_at] = [ phys(ring), 0, 0, TrbType.link << 10 | trb_toggle | (_command_cycle ? trb_cycle : 0) ];
        _command_at = 0;
        _command_cycle = !_command_cycle;
    }
    uint[4]* t = &ring[_command_at++];
    *t = [ param, 0, 0, control | (_command_cycle ? trb_cycle : 0) ];
    platform.dma_barrier();
    wr(cast(uint*)_db, 0);
    if (drain(phys(t)))
        return _done_cc == cc_success;
    fail();
    return false;
}


unittest
{
    static if (is(typeof(platform.sim_faults)))
    {
        import urt.mem.pagepool : page_alloc, page_free;

        static struct Log
        {
            UsbPeer peer;
            uint attached, detached;
            uint finished;
            UsbTransfer.Status status;
        }
        __gshared Log log;
        static void on_event(void*, UsbEvent event, ref const UsbEventInfo info) nothrow @nogc
        {
            if (event == UsbEvent.attached)
            {
                log.peer = info.peer;
                ++log.attached;
            }
            else if (event == UsbEvent.detached)
                ++log.detached;
        }
        static void done(ref UsbTransfer x) nothrow @nogc
        {
            ++log.finished;
            log.status = x.status;
        }
        static void pump() nothrow @nogc
        {
            foreach (_; 0 .. 128)
            {
                usb_hw_service(0, size_t.max);
                MonoTime when;
                if (usb_hw_next_wakeup(0, when) && when < getTime() + 1.seconds)
                    while (getTime() < when) {}
            }
        }
        static bool released() nothrow @nogc
        {
            foreach (ref e; _eps)
                if (e.ring)
                    return false;
            return _mem is null;
        }
        static void open_and_claim() nothrow @nogc
        {
            UsbConfig cfg;
            uint before = log.attached;
            assert(usb_hw_open(0, cfg, &on_event, null));
            pump();
            assert(log.attached == before + 1);
            assert(usb_hw_set_configuration(log.peer, 1));
            pump();
            assert(usb_hw_claim_interface(log.peer, 0, 0));
        }

        platform.sim_plug(true);
        open_and_claim();
        assert(usb_hw_device_descriptor(log.peer)[8] == 0x09 && usb_hw_config_descriptor(log.peer).length == 32);

        // bulk both ways: an OUT larger than the bounce buffer comes back over INs that wrap the ring
        UsbTransfer out_, in_, ctl;
        out_.endpoint = 2;
        in_.endpoint = 0x81;
        out_.callback = in_.callback = ctl.callback = &done;
        out_.page = page_alloc(1000);
        foreach (i, ref b; cast(ubyte[])out_.page.data)
            b = cast(ubyte)i;
        in_.page = page_alloc(1024);
        foreach (n; 0 .. 12)
        {
            in_.page.length = 1024;
            log.finished = 0;
            assert(usb_hw_submit(log.peer, in_) && usb_hw_submit(log.peer, out_));
            pump();
            assert(log.finished == 2 && log.status == UsbTransfer.Status.complete && in_.page.data == out_.page.data);
        }

        // a stalled request fails alone, and a control IN shorter than asked reports its length
        ctl.setup = UsbSetup(UsbRequestType.vendor, 1, 0, 0, 0);
        assert(usb_hw_submit(log.peer, ctl));
        pump();
        assert(log.status == UsbTransfer.Status.stalled);
        ctl.setup = UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.device << 8, 0, 64);
        ctl.page = page_alloc(64);
        assert(usb_hw_submit(log.peer, ctl));
        pump();
        assert(log.status == UsbTransfer.Status.complete && ctl.page.length == 18);

        // cancelled, an endpoint takes the next transfer
        in_.page.length = 1024;
        assert(usb_hw_submit(log.peer, in_));
        usb_hw_cancel(log.peer, in_);
        pump();
        assert(log.status == UsbTransfer.Status.cancelled && !_failed);
        log.finished = 0;
        assert(usb_hw_submit(log.peer, in_) && usb_hw_submit(log.peer, out_));
        pump();
        assert(log.finished == 2 && in_.page.length == 1000);

        // unplugged, everything of the device's goes back
        platform.sim_plug(false);
        pump();
        assert(log.detached == 1 && !_slot && !_eps[1].ring && !_eps[3].ring && !_eps[4].ring && !_failed);
        platform.sim_plug(true);
        pump();
        assert(log.attached == 2);
        usb_hw_close(0);
        assert(released());

        // a command that never completes: the transfer is handed back, the device goes, its memory stays
        open_and_claim();
        in_.page.length = 1024;
        assert(usb_hw_submit(log.peer, in_));
        platform.sim_faults.hang = true;
        usb_hw_cancel(log.peer, in_);
        assert(_failed);
        log.finished = 0;
        uint before = log.detached;
        pump();
        assert(log.finished == 1 && log.status == UsbTransfer.Status.cancelled && log.detached == before + 1);
        assert(_eps[1].ring && _eps[3].ring && _mem && !usb_hw_submit(log.peer, in_));
        MonoTime retry;
        assert(usb_hw_next_wakeup(0, retry) && retry == _retry_at && retry > getTime());

        // one that will not start is tried again, and takes the device up once it does
        platform.sim_faults.hang = false;
        platform.sim_faults.wont_start = true;
        _retry_at = MonoTime();
        pump();
        assert(_failed && !_slot && !_eps[1].ring && _retry_at > getTime());
        platform.sim_faults.wont_start = false;
        before = log.attached;
        _retry_at = MonoTime();
        pump();
        assert(!_failed && log.attached == before + 1 && usb_hw_set_configuration(log.peer, 1));
        pump();
        assert(usb_hw_claim_interface(log.peer, 0, 0) && usb_hw_submit(log.peer, in_));

        // refused a slot or an address, a device that stays connected is taken up after the restart
        foreach (type; [ TrbType.enable_slot, TrbType.address_device ])
        {
            platform.sim_plug(false);
            pump();
            before = log.attached;
            platform.sim_faults.refuse = cast(ubyte)type;
            platform.sim_plug(true);
            pump();
            assert(_failed && !platform.sim_faults.refuse && log.attached == before && _retry_at > getTime());
            _retry_at = MonoTime();
            pump();
            assert(!_failed && log.attached == before + 1);
        }

        // a reset that takes its time is left to it, with the port out of use, then given up on
        platform.sim_faults.hang = true;
        platform.sim_plug(false);
        pump();
        assert(_failed);
        platform.sim_plug(true);
        platform.sim_faults.hang = false;
        platform.sim_faults.wont_reset = true;
        before = log.attached;
        _retry_at = MonoTime();
        foreach (_; 0 .. 8)
        {
            usb_hw_service(0, size_t.max);
            assert(_failed && _retry_at < getTime() + 1.seconds);
            while (getTime() < _retry_at) {}
        }
        assert(_step == Step.resetting && released() && getTime() < _step_until && !usb_hw_submit(log.peer, in_));
        _step_until = MonoTime();
        usb_hw_service(0, size_t.max);
        assert(_failed && _step == Step.halt && _retry_at > getTime() + 1.seconds);
        _retry_at = MonoTime();
        pump();
        assert(_failed && _step == Step.halt && log.attached == before && _retry_at > getTime() + 1.seconds);
        platform.sim_finish_reset();
        _retry_at = MonoTime();
        pump();
        assert(!_failed && log.attached == before + 1 && usb_hw_set_configuration(log.peer, 1));
        pump();
        assert(usb_hw_claim_interface(log.peer, 0, 0) && usb_hw_submit(log.peer, in_));

        // one that will not halt keeps its memory through every attempt
        platform.sim_faults.hang = true;
        usb_hw_cancel(log.peer, in_);
        platform.sim_faults.wont_halt = true;
        _retry_at = MonoTime();
        platform.sim_plug(false);
        platform.sim_plug(true);
        pump();
        assert(_failed && _eps[3].ring && _mem && _retry_at > getTime() && !usb_hw_service(0, size_t.max));

        // closed while it will not halt, the port keeps the memory and stays shut until it does
        usb_hw_close(0);
        UsbConfig cfg;
        assert(_eps[3].ring && _mem && !usb_hw_open(0, cfg, &on_event, null) && _mem);
        platform.sim_faults = platform.sim_faults.init;
        open_and_claim();

        // the same for a slot the controller will not give up
        platform.sim_faults.refuse = TrbType.disable_slot;
        platform.sim_plug(false);
        pump();
        assert(_failed && _eps[1].ring);
        usb_hw_close(0);
        assert(released());

        // and for an endpoint whose ring could not be moved on
        platform.sim_plug(true);
        open_and_claim();
        in_.page.length = 1024;
        assert(usb_hw_submit(log.peer, in_));
        platform.sim_faults.refuse = TrbType.set_dequeue;
        usb_hw_cancel(log.peer, in_);
        assert(_failed && _eps[3].ring);
        pump();
        usb_hw_close(0);
        assert(released());

        platform.sim_plug(false);
        page_free(in_.page);
        page_free(out_.page);
        page_free(ctl.page);
    }
}
