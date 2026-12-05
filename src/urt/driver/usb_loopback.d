// A host port and a device port joined by a virtual cable, for proving USB consumers without hardware.
module urt.driver.usb_loopback;

debug
{
    version (Windows)
        version = UsbLoopback;
    else version (linux)
        version = UsbLoopback;
}

version (UsbLoopback):

import urt.driver.usb;
import urt.driver.usb_core;
import urt.mem.pagepool : Page, page_free;
import urt.time : MonoTime;

nothrow @nogc:


enum uint num_usb = 2;
enum bool usb_host_ports = true, usb_gadget_ports = true;
enum ubyte loopback_host = 0;
enum ubyte loopback_device = 1;
enum ubyte loopback_dma_alignment = 32;   // the MT7621 cache line, so consumers are held to a real controller's rules

// Plugging and unplugging the virtual cable; plugged from the start.
void usb_loopback_cable(bool plugged)
{
    _cable = plugged;
    relink();
}


package:

UsbPortInfo usb_hw_port_info(ubyte port)
    => port == loopback_host ? UsbPortInfo("loop-host", null, UsbSpeed.full, true, false, false, false, 0, loopback_dma_alignment)
                             : UsbPortInfo("loop-device", null, UsbSpeed.full, false, true, false, false, 1, loopback_dma_alignment);

void usb_hw_set_ready_callback(UsbReadyCallback cb)
{
    _ready = cb;
}

bool usb_hw_open(ubyte port, ref const UsbConfig cfg, UsbEventCallback cb, void* context)
{
    _cores[port] = Core.init;
    _cores[port].open(port, port == loopback_host ? UsbRole.host : UsbRole.device, cb, context);
    _work[port].clear();
    relink();
    return true;
}

void usb_hw_close(ubyte port)
{
    if (port == loopback_host)
        drop_controls(UsbTransfer.Status.gone);
    _cores[port].close();
    _work[port].clear();
    relink();
}

UsbRole usb_hw_role(ubyte port)
    => _cores[port].role;

bool usb_hw_service(ubyte port, size_t budget)
{
    Work w;
    while (_work[port].pop(w))
    {
        Core* core = &_cores[port];
        final switch (w.kind)
        {
            case Work.Kind.connect:         core.on_connect(UsbSpeed.full);     break;
            case Work.Kind.disconnect:      core.on_disconnect();               break;
            case Work.Kind.reset_done:      core.on_reset_done(UsbSpeed.full);  break;
            case Work.Kind.host_present:    core.on_host_present();             break;
            case Work.Kind.host_gone:       core.on_host_gone();                break;
            case Work.Kind.bus_reset:       core.on_bus_reset();                break;
            case Work.Kind.setup:
                UsbTransfer* x = _ctl_head;
                if (!x || x !is w.xfer || !_visible)
                    break;
                core.on_setup(x.setup, x.setup.is_in ? null : x.page);
                break;
        }
    }
    return _cores[port].service(budget);
}

bool usb_hw_next_wakeup(ubyte port, out MonoTime when)
    => _cores[port].next_wakeup(when);

bool usb_hw_device_start(ubyte port, const(UsbIdentity)* identity)
{
    _cores[port].device_start(identity);
    relink();
    return true;
}

void usb_hw_device_stop(ubyte port)
{
    _cores[port].device_stop();
    relink();
}

bool usb_hw_setup_reply(UsbPeer peer, Page* data, bool stall)
{
    if (peer.port == loopback_device)
        return _cores[loopback_device].setup_reply(peer, data, stall);
    if (data)
        page_free(data);
    return false;
}

const(ubyte)[] usb_hw_device_descriptor(UsbPeer peer)
    => peer.port == loopback_host ? _cores[loopback_host].device_descriptor(peer) : null;

const(ubyte)[] usb_hw_config_descriptor(UsbPeer peer)
    => peer.port == loopback_host ? _cores[loopback_host].config_descriptor(peer) : null;

const(char)[] usb_hw_peer_string(UsbPeer peer, UsbPeerString which)
    => peer.port == loopback_host ? _cores[loopback_host].peer_string(peer, which) : null;

const(ubyte)[] usb_hw_peer_path(UsbPeer peer)
    => peer.port == loopback_host ? _cores[loopback_host].peer_path(peer) : null;

UsbSpeed usb_hw_peer_speed(UsbPeer peer)
    => UsbSpeed.full;

bool usb_hw_set_configuration(UsbPeer peer, ubyte value)
    => peer.port == loopback_host && _cores[loopback_host].set_configuration(peer, value);

bool usb_hw_submit(UsbPeer peer, ref UsbTransfer xfer)
{
    if (peer.port != loopback_host || xfer.endpoint != 0)
        assert(false, "TODO: loopback data endpoints");
    return _cores[loopback_host].submit_control(peer, xfer);
}

void usb_hw_cancel(UsbPeer peer, ref UsbTransfer xfer)
{
    if (peer.port != loopback_host)
        return;
    if (!unlink_control(&xfer))
        return;
    _cores[loopback_host].cancel(&xfer);
    ring();
}


private:

alias Core = UsbPortCore!LoopbackHw;

struct LoopbackHw
{
static nothrow @nogc:
    enum bool host = true, gadget = true;

    void bus_reset(ubyte port)
    {
        drop_controls(UsbTransfer.Status.cancelled);
        push(loopback_device, Work.Kind.bus_reset);
        push(loopback_host, Work.Kind.reset_done);
    }

    void control(ubyte port, ubyte address, ubyte max_packet, UsbTransfer* xfer)
    {
        if (!_visible || _cores[loopback_device].address != address)
        {
            _cores[loopback_host].complete(xfer, UsbTransfer.Status.timeout);
            ring();
            return;
        }
        xfer.next = null;
        if (_ctl_tail)
            _ctl_tail.next = xfer;
        else
        {
            _ctl_head = xfer;
            dispatch_head();
        }
        _ctl_tail = xfer;
    }

    void ep0_reply(ubyte port, const(void)[] data, bool stall)
    {
        UsbTransfer* x = _ctl_head;
        if (!x)
            return;
        _ctl_head = x.next;
        if (!_ctl_head)
            _ctl_tail = null;
        if (_head_cancelled)
            _head_cancelled = false;
        else if (stall)
            _cores[loopback_host].complete(x, UsbTransfer.Status.stalled);
        else
        {
            if (x.setup.is_in && x.page)
            {
                size_t n = x.page.length;
                if (n > x.setup.length)
                    n = x.setup.length;
                if (n > data.length)
                    n = data.length;
                x.page.length = cast(ushort)n;
                (cast(ubyte[])x.page.data)[] = (cast(const(ubyte)[])data)[0 .. n];
            }
            _cores[loopback_host].complete(x, UsbTransfer.Status.complete);
        }
        if (_ctl_head)
            dispatch_head();
        ring();
    }
}

struct Work
{
    enum Kind : ubyte
    {
        connect,
        disconnect,
        reset_done,
        host_present,
        host_gone,
        bus_reset,
        setup,
    }

    UsbTransfer* xfer;
    Kind kind;
}

struct WorkQueue
{
nothrow @nogc:
    Work[16] items;
    ubyte head;
    ubyte count;

    void clear()
    {
        head = count = 0;
    }

    void push(Work w)
    {
        assert(count < items.length, "loopback work queue overflow");
        items[(head + count++) % items.length] = w;
    }

    bool pop(out Work w)
    {
        if (!count)
            return false;
        w = items[head];
        head = cast(ubyte)((head + 1) % items.length);
        --count;
        return true;
    }
}

__gshared Core[num_usb] _cores;
__gshared WorkQueue[num_usb] _work;
__gshared UsbReadyCallback _ready;
__gshared UsbTransfer* _ctl_head;
__gshared UsbTransfer* _ctl_tail;
__gshared bool _cable = true;
__gshared bool _vbus;
__gshared bool _visible;
__gshared bool _head_cancelled;

void ring()
{
    if (_ready)
        _ready();
}

void push(ubyte port, Work.Kind kind, UsbTransfer* xfer = null)
{
    if (_cores[port].role == UsbRole.none)
        return;
    _work[port].push(Work(xfer, kind));
    ring();
}

// The cable carries VBUS while the host port is open; the device shows on the bus once it is started as well.
void relink()
{
    bool vbus = _cable && _cores[loopback_host].role == UsbRole.host && _cores[loopback_device].role == UsbRole.device;
    bool visible = vbus && _cores[loopback_device].started;
    if (visible != _visible && !visible)
    {
        drop_controls(UsbTransfer.Status.gone);
        push(loopback_host, Work.Kind.disconnect);
    }
    if (vbus != _vbus)
        push(loopback_device, vbus ? Work.Kind.host_present : Work.Kind.host_gone);
    if (visible != _visible && visible)
        push(loopback_host, Work.Kind.connect);
    _vbus = vbus;
    _visible = visible;
}

void dispatch_head()
{
    push(loopback_device, Work.Kind.setup, _ctl_head);
}

void drop_controls(UsbTransfer.Status status)
{
    UsbTransfer* x = _ctl_head;
    _ctl_head = _ctl_tail = null;
    _head_cancelled = false;
    while (x)
    {
        UsbTransfer* next = x.next;
        _cores[loopback_host].complete(x, status);
        x = next;
    }
}

// The device may be answering the head already; its reply is then swallowed.
bool unlink_control(UsbTransfer* xfer)
{
    if (_ctl_head is xfer)
    {
        if (_head_cancelled)
            return false;
        _head_cancelled = true;
        return true;
    }
    for (UsbTransfer* t = _ctl_head; t && t.next; t = t.next)
    {
        if (t.next !is xfer)
            continue;
        t.next = xfer.next;
        if (_ctl_tail is xfer)
            _ctl_tail = t;
        return true;
    }
    return false;
}


unittest
{
    import urt.mem.pagepool : page_alloc;

    enum ubyte vendor_read = 0x01, vendor_write = 0x02;
    enum size_t headroom = 96;
    static immutable ubyte[4] beef = [ 0xDE, 0xAD, 0xBE, 0xEF ];
    __gshared Page* sent_page;

    static struct Log
    {
        UsbEvent[16] events;
        UsbPeer peer;
        size_t count;
    }

    static void on_event(void* context, UsbEvent event, ref const UsbEventInfo info) nothrow @nogc
    {
        Log* log = cast(Log*)context;
        log.events[log.count++] = event;
        if (event == UsbEvent.attached || event == UsbEvent.connected)
            log.peer = info.peer;
        if (event != UsbEvent.setup)
            return;
        switch (info.setup.request)
        {
            case 0x22:
                assert((info.setup.request_type & UsbRequestType.type_mask) == UsbRequestType.class_ && !info.data);
                usb_setup_reply(info.peer, null);
                break;
            case vendor_read:
                Page* reply = page_alloc(4);
                (cast(ubyte[])reply.data)[] = beef[];
                usb_setup_reply(info.peer, reply);
                break;
            case vendor_write:
                assert(info.data is sent_page && info.data.data == "hello");
                usb_setup_reply(info.peer, null);
                break;
            default:
                assert(false);
        }
    }


    static immutable ubyte[18] device = [ 18, 1, 0x00, 0x02, 0, 0, 0, 64, 0x34, 0x12, 0x78, 0x56, 0x00, 0x01, 1, 2, 3, 1 ];
    static immutable ubyte[9] config = [ 9, 2, 9, 0, 0, 1, 0, 0x80, 50 ];
    static immutable const(ubyte)[][1] configs = [ config[] ];
    static immutable const(char)[][3] strings = [ "OpenWatt", "Loopback", "0042" ];
    UsbIdentity identity = UsbIdentity(device[], configs[], strings[]);

    Log host_log, device_log;
    UsbPort host, dev;
    UsbConfig hc = UsbConfig(UsbMode.host);
    UsbConfig dc = UsbConfig(UsbMode.device);
    assert(usb_find_port("loop-device") == loopback_device);
    assert(usb_open(host, loopback_host, hc, &on_event, &host_log).succeeded);
    assert(usb_open(dev, loopback_device, dc, &on_event, &device_log).succeeded);
    assert(usb_device_start(dev, &identity).succeeded);

    void pump()
    {
        foreach (_; 0 .. 64)
        {
            usb_service(dev);
            usb_service(host);
            MonoTime when;
            if (usb_next_wakeup(host, when))
            {
                import urt.time : getTime;
                while (getTime() < when) {}
            }
        }
    }

    pump();
    assert(host_log.count == 1 && host_log.events[0] == UsbEvent.attached);
    UsbPeer peer = host_log.peer;
    UsbDeviceDescriptor dd;
    assert(usb_parse_device_descriptor(usb_device_descriptor(peer), dd));
    assert(dd.vendor_id == 0x1234 && dd.product_id == 0x5678);
    assert(usb_config_descriptor(peer)[] == config[]);
    assert(usb_peer_string(peer, UsbPeerString.manufacturer) == "OpenWatt");
    assert(usb_peer_string(peer, UsbPeerString.product) == "Loopback");
    assert(usb_peer_string(peer, UsbPeerString.serial) == "0042");

    assert(usb_set_configuration(peer, 1).succeeded);
    pump();
    assert(host_log.events[host_log.count - 1] == UsbEvent.configured);
    assert(device_log.events[device_log.count - 1] == UsbEvent.configured);

    static bool done;
    UsbTransfer line_state;
    line_state.setup = UsbSetup(UsbRequestType.class_ | UsbRequestType.interface_, 0x22, 3, 0, 0);
    line_state.callback = (ref UsbTransfer x) { done = x.status == UsbTransfer.Status.complete; };
    assert(usb_submit(peer, line_state).succeeded);
    pump();
    assert(done && device_log.events[device_log.count - 1] == UsbEvent.setup);

    // a consumer's page goes to the driver with its metadata in the headroom and comes back the same page, metadata intact
    static Page* returned;
    static UsbTransfer.Status read_status;
    UsbTransfer read;
    read.setup = UsbSetup(usb_dir_in | UsbRequestType.vendor, vendor_read, 0, 0, 64);
    read.page = page_alloc(64, loopback_dma_alignment, headroom);
    Page* mine = read.page;
    ushort offset = mine.offset;
    assert(mine.headroom >= headroom && cast(size_t)mine.data.ptr % loopback_dma_alignment == 0);
    ubyte[] meta = (cast(ubyte*)mine.data.ptr - headroom)[0 .. headroom];
    foreach (i, ref b; meta)
        b = cast(ubyte)i;
    read.callback = (ref UsbTransfer x) { returned = x.page; read_status = x.status; };
    assert(usb_submit(peer, read).succeeded);
    pump();
    assert(read_status == UsbTransfer.Status.complete && returned is mine && mine.offset == offset);
    assert(cast(const(ubyte)[])mine.data == beef[]);
    foreach (i, b; meta)
        assert(b == cast(ubyte)i);
    page_free(mine);

    UsbTransfer write;
    write.setup = UsbSetup(UsbRequestType.vendor, vendor_write, 0, 0, 5);
    write.page = sent_page = page_alloc(5, loopback_dma_alignment, headroom);
    (cast(char[])write.page.data)[] = "hello";
    write.callback = (ref UsbTransfer x) { returned = x.page; read_status = x.status; };
    assert(usb_submit(peer, write).succeeded);
    pump();
    assert(read_status == UsbTransfer.Status.complete && returned is sent_page);
    page_free(sent_page);

    usb_loopback_cable(false);
    pump();
    assert(host_log.events[host_log.count - 1] == UsbEvent.detached);
    assert(device_log.events[device_log.count - 1] == UsbEvent.disconnected);
    assert(usb_device_descriptor(peer).length == 0);

    usb_loopback_cable(true);
    pump();
    assert(host_log.events[host_log.count - 1] == UsbEvent.attached);
    assert(host_log.peer.generation != peer.generation);

    // restarted with the host still present, the gadget is a new session to it
    UsbPeer session = device_log.peer;
    device_log.count = 0;
    usb_device_stop(dev);
    assert(usb_device_start(dev, &identity).succeeded);
    assert(device_log.count == 2 && device_log.events[0] == UsbEvent.disconnected && device_log.events[1] == UsbEvent.connected);
    assert(device_log.peer.generation != session.generation);
    pump();
    assert(host_log.events[host_log.count - 1] == UsbEvent.attached);

    usb_close(dev);
    pump();
    assert(host_log.events[host_log.count - 1] == UsbEvent.detached);
    usb_close(host);

    // unplugged while its strings are read, a device leaves nothing behind
    assert(usb_open(host, loopback_host, UsbConfig(UsbMode.host), &on_event, &host_log).succeeded);
    assert(usb_open(dev, loopback_device, UsbConfig(UsbMode.device), &on_event, &device_log).succeeded);
    assert(usb_device_start(dev, &identity).succeeded);
    host_log.count = device_log.count = 0;
    auto peers = &__traits(getMember, _cores[loopback_host], "_peers");
    while (!(*peers)[0].text)
    {
        usb_service(dev);
        usb_service(host);
    }
    usb_loopback_cable(false);
    pump();
    assert(host_log.count == 0 && !(*peers)[0].config && !(*peers)[0].text);
    usb_loopback_cable(true);
    usb_close(dev);
    usb_close(host);

    // reopened, neither port takes a handle from the same point of the session before
    UsbPeer old_device, old_host;
    foreach (round; 0 .. 2)
    {
        assert(usb_open(host, loopback_host, UsbConfig(UsbMode.host), &on_event, &host_log).succeeded);
        assert(usb_open(dev, loopback_device, UsbConfig(UsbMode.device), &on_event, &device_log).succeeded);
        assert(usb_device_start(dev, &identity).succeeded);
        host_log.count = device_log.count = 0;
        pump();
        assert(usb_device_descriptor(host_log.peer).length);
        if (round)
        {
            UsbTransfer stale;
            stale.setup = UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.device << 8, 0, 0);
            assert(!usb_device_descriptor(old_device).length && usb_submit(old_device, stale).failed);
            assert(device_log.peer != old_host);
        }
        old_device = host_log.peer;
        old_host = device_log.peer;
        usb_close(dev);
        usb_close(host);
    }
}
