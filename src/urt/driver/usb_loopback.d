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

bool usb_hw_claim_interface(UsbPeer peer, ubyte interface_, ubyte alt)
    => peer.port == loopback_host && _cores[loopback_host].claim_interface(peer, interface_, alt);

void usb_hw_release_interface(UsbPeer peer, ubyte interface_)
{
    if (peer.port < _cores.length)
    {
        _cores[peer.port].release_interface(peer, interface_);
        ring();
    }
}

bool usb_hw_submit(UsbPeer peer, ref UsbTransfer xfer)
    => _cores[peer.port].submit(peer, xfer);

void usb_hw_cancel(UsbPeer peer, ref UsbTransfer xfer)
{
    if (xfer.endpoint)
    {
        if (!_cores[peer.port].cancel_data(peer, &xfer))
            return;
    }
    else
    {
        if (peer.port != loopback_host || !unlink_control(&xfer))
            return;
        _cores[loopback_host].cancel(&xfer);
    }
    ring();
}


private:

alias Core = UsbPortCore!LoopbackHw;

struct LoopbackHw
{
static nothrow @nogc:
    enum bool host = true, gadget = true;
    enum ubyte endpoints = 15;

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

    void kick(ubyte port, ubyte slot, ubyte endpoint)
    {
        move_data(endpoint);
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

// Moves bytes from the sending side's head transfers into the receiving side's, as the bus would: a transfer ends at
// a short packet (a zero-length one included) and an IN ends when its page is full.
void move_data(ubyte address)
{
    UsbEndpoint* h = _visible ? _cores[loopback_host].endpoint_at(0, address) : null;
    UsbEndpoint* d = _visible ? _cores[loopback_device].endpoint_at(0, address) : null;
    if (!h || !d || !h.open || !d.open)
        return;
    bool in_ = (address & usb_dir_in) != 0;
    UsbEndpoint* src = in_ ? d : h;
    UsbEndpoint* dst = in_ ? h : d;
    ref Core src_core = _cores[in_ ? loopback_device : loopback_host];
    ref Core dst_core = _cores[in_ ? loopback_host : loopback_device];
    bool moved;
    while (src.head && dst.head)
    {
        Page* sp = src.head.page;
        Page* dp = dst.head.page;
        size_t have = (sp ? sp.length : 0) - src.progress;
        size_t room = (dp ? dp.length : 0) - dst.progress;
        size_t n = have < room ? have : room;
        if (n)
            (cast(ubyte[])dp.data)[dst.progress .. dst.progress + n] = (cast(const(ubyte)[])sp.data)[src.progress .. src.progress + n];
        src.progress += n;
        dst.progress += n;
        bool short_end;
        if (src.progress == (sp ? sp.length : 0))
        {
            size_t total = src.progress;
            short_end = total % d.max_packet != 0 || total == 0 || src.head.zero_packet;
            src_core.ep_done(src, UsbTransfer.Status.complete);
        }
        if (short_end || dst.progress == (dp ? dp.length : 0))
        {
            if (dp)
                dp.length = dst.progress;
            dst_core.ep_done(dst, UsbTransfer.Status.complete);
        }
        moved = true;
    }
    if (moved)
        ring();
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
    __gshared UsbTransfer* watched;
    __gshared bool watched_delivered;

    static struct Log
    {
        UsbEvent[32] events;
        UsbPeer peer;
        size_t count;
        ubyte alt;
    }

    static void on_event(void* context, UsbEvent event, ref const UsbEventInfo info) nothrow @nogc
    {
        Log* log = cast(Log*)context;
        log.events[log.count++] = event;
        if (event == UsbEvent.attached || event == UsbEvent.connected)
            log.peer = info.peer;
        if (event == UsbEvent.interface_changed)
            log.alt = info.alt;
        if (event == UsbEvent.disconnected || event == UsbEvent.detached)
            assert(!watched || watched_delivered, "transfers are delivered before the peer is reported gone");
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
    static immutable ubyte[41] config = [ 9, 2, 41, 0, 1, 1, 0, 0x80, 50,
                                          9, 4, 0, 0, 2, 0xFF, 0, 0, 0,
                                          7, 5, 0x81, 2, 64, 0, 0,
                                          7, 5, 0x02, 2, 64, 0, 0,
                                          9, 4, 0, 1, 0, 0xFF, 0, 0, 0 ];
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

    // bulk: the device's IN transfer reaches the host in page-sized pieces, ending at its short last packet
    static UsbTransfer.Status[8] statuses;
    static ubyte finished;
    static void record(ref UsbTransfer x) nothrow @nogc
    {
        statuses[finished++] = x.status;
        watched_delivered |= &x is watched;
    }

    UsbPeer gadget = device_log.peer;
    UsbTransfer send, recv0, recv1;
    send.endpoint = recv0.endpoint = recv1.endpoint = usb_dir_in | 1;
    send.callback = recv0.callback = recv1.callback = &record;
    send.page = page_alloc(100);
    foreach (i, ref b; cast(ubyte[])send.page.data)
        b = cast(ubyte)i;
    assert(usb_submit(gadget, send).failed == false);
    assert(usb_submit(peer, recv0).failed, "an unclaimed interface's endpoints are closed");
    assert(usb_claim_interface(peer, 0, 0).succeeded);
    recv0.page = page_alloc(128, loopback_dma_alignment);
    recv0.page.length = 64;
    recv1.page = page_alloc(64, loopback_dma_alignment);
    assert(usb_submit(peer, recv0).succeeded && usb_submit(peer, recv1).succeeded);
    pump();
    assert(finished == 3 && statuses[0 .. 3] == [ UsbTransfer.Status.complete, UsbTransfer.Status.complete, UsbTransfer.Status.complete ]);
    assert(recv0.page.length == 64 && recv1.page.length == 36 && (cast(ubyte[])recv1.page.data)[0] == 64);

    // a full last packet does not end the transfer, unless a zero-length packet follows it
    finished = 0;
    send.page.length = 64;
    recv0.page.length = recv1.page.length = 64;
    recv0.page.length = 128;
    assert(usb_submit(peer, recv0).succeeded && usb_submit(gadget, send).succeeded);
    pump();
    assert(finished == 1 && recv0.is_pending);
    send.page.length = 10;
    assert(usb_submit(gadget, send).succeeded);
    pump();
    assert(finished == 3 && recv0.page.length == 74);
    recv0.page.length = 128;
    send.page.length = 64;
    send.zero_packet = true;
    assert(usb_submit(peer, recv0).succeeded && usb_submit(gadget, send).succeeded);
    pump();
    assert(finished == 5 && recv0.page.length == 64);

    // OUT, then a cancelled IN
    finished = 0;
    UsbTransfer out_, sink;
    out_.endpoint = 2;
    sink.endpoint = 2;
    out_.callback = sink.callback = &record;
    out_.page = page_alloc(5);
    (cast(char[])out_.page.data)[] = "hello";
    sink.page = page_alloc(64, loopback_dma_alignment);
    assert(usb_submit(gadget, sink).succeeded && usb_submit(peer, out_).succeeded);
    pump();
    assert(finished == 2 && sink.page.data == "hello");
    recv1.page.length = 64;
    assert(usb_submit(peer, recv1).succeeded);
    usb_cancel(peer, recv1);
    pump();
    assert(finished == 3 && statuses[2] == UsbTransfer.Status.cancelled);

    // an alternate setting without endpoints closes them on both sides
    assert(usb_claim_interface(peer, 0, 1).succeeded);
    pump();
    assert(host_log.events[host_log.count - 1] == UsbEvent.interface_changed && host_log.alt == 1);
    assert(device_log.events[device_log.count - 1] == UsbEvent.interface_changed && device_log.alt == 1);
    assert(usb_submit(peer, recv1).failed && usb_submit(gadget, send).failed);
    assert(usb_claim_interface(peer, 0, 0).succeeded);
    pump();
    assert(host_log.alt == 0 && device_log.alt == 0);

    // unplugging completes what is queued as gone
    finished = 0;
    assert(usb_submit(gadget, send).succeeded);
    watched = &send;
    usb_loopback_cable(false);
    pump();
    assert(finished == 1 && statuses[0] == UsbTransfer.Status.gone);
    watched = null;
    page_free(send.page);
    page_free(recv0.page);
    page_free(recv1.page);
    page_free(out_.page);
    page_free(sink.page);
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

    // a callback may close the port from inside the teardown that delivered it
    __gshared UsbPort* closing;
    static void close_port(ref UsbTransfer) nothrow @nogc
    {
        bool closed = !is_open(*closing);
        usb_close(*closing);
        if (closed)
            foreach (ubyte port; 0 .. num_usb)
                assert(usb_open(*closing, port, UsbConfig(usb_port_info(port).host ? UsbMode.host : UsbMode.device), &on_event, null).failed);
    }
    closing = &host;
    UsbTransfer last;
    last.endpoint = 0x81;
    last.callback = &close_port;
    last.page = page_alloc(64, loopback_dma_alignment);
    foreach (how; 0 .. 3)
    {
        assert(usb_open(host, loopback_host, UsbConfig(UsbMode.host), &on_event, &host_log).succeeded);
        assert(usb_open(dev, loopback_device, UsbConfig(UsbMode.device), &on_event, &device_log).succeeded);
        assert(usb_device_start(dev, &identity).succeeded);
        host_log.count = device_log.count = 0;
        pump();
        assert(usb_set_configuration(host_log.peer, 1).succeeded);
        pump();
        assert(usb_claim_interface(host_log.peer, 0, 0).succeeded && usb_submit(host_log.peer, last).succeeded);
        host_log.count = 0;
        if (how == 2)
            usb_close(host);
        else if (how == 1)
        {
            usb_loopback_cable(false);
            pump();
        }
        else
            assert(usb_claim_interface(host_log.peer, 0, 0).failed);
        assert(!host.is_open && host_log.count == (how != 1));
        usb_loopback_cable(true);
        usb_close(dev);
    }
    closing = &dev;
    foreach (how; 0 .. 3)
    {
        assert(usb_open(host, loopback_host, UsbConfig(UsbMode.host), &on_event, &host_log).succeeded);
        assert(usb_open(dev, loopback_device, UsbConfig(UsbMode.device), &on_event, &device_log).succeeded);
        assert(usb_device_start(dev, &identity).succeeded);
        host_log.count = device_log.count = 0;
        pump();
        assert(usb_set_configuration(host_log.peer, 1).succeeded);
        pump();
        last.endpoint = 2;
        assert(usb_submit(device_log.peer, last).succeeded);
        device_log.count = 0;
        if (how == 2)
            usb_close(dev);
        else if (how == 1)
            usb_loopback_cable(false);
        else
            assert(usb_set_configuration(host_log.peer, 1).succeeded);
        pump();
        assert(!dev.is_open && device_log.count == (how != 1));
        usb_loopback_cable(true);
        usb_close(host);
    }
    page_free(last.page);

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
