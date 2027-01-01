// Enumeration, standard requests and transfer queues, for controllers that leave them to software (not OS stacks).
// xHCI takes SET_ADDRESS itself; a fixed-function controller uses the sessions and queues alone.
module urt.driver.usb_core;

import urt.driver.usb;
import urt.mem.alloc : free, realloc;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.string.uni : uni_convert;
import urt.time : MonoTime, getTime, msecs;

nothrow @nogc:


enum ubyte max_peers = 1;   // grows with hub support

// A data endpoint's FIFO. progress belongs to the backend: how much of the head transfer has moved.
struct UsbEndpoint
{
    UsbTransfer* head;
    UsbTransfer* tail;
    ushort max_packet;
    ushort progress;
    UsbTransferType type;
    ubyte interface_;
    ubyte interval;
    bool open;
}

// One count for every port, which outlives them, so a reopened port does not repeat a recent peer. It wraps after 65,536.
ushort new_generation()
    => ++_last_generation;

private __gshared ushort _last_generation;

// Hw: host, gadget (a device port software describes), endpoints (the highest number); static bus_reset and control for a
// host, ep0_reply for a gadget, kick for a queued data transfer, ep_close if it cares. Results: on_reset_done(), complete() and ep_done().
struct UsbPortCore(Hw)
{
nothrow @nogc:
    alias UsbEndpoints = UsbEndpoint[2][Hw.endpoints];

    UsbEventCallback callback;
    void* context;
    ubyte port;
    UsbRole role;

    void open(ubyte port, UsbRole role, UsbEventCallback callback, void* context)
    {
        this.port = port;
        this.role = role;
        this.callback = callback;
        this.context = context;
        _generation = new_generation();
    }

    // Queues a finished transfer for delivery from the next service().
    void complete(UsbTransfer* xfer, UsbTransfer.Status status)
    {
        xfer.status = status;
        xfer.next = null;
        if (_done_tail)
            _done_tail.next = xfer;
        else
            _done_head = xfer;
        _done_tail = xfer;
    }

    // The backend has already dropped xfer from its own queues; one that completed first keeps its status.
    void cancel(UsbTransfer* xfer)
    {
        for (UsbTransfer* t = _done_head; t; t = t.next)
            if (t is xfer)
                return;
        complete(xfer, UsbTransfer.Status.cancelled);
    }

    bool service(size_t budget)
    {
        static if (Hw.host)
            host_service();
        return deliver(budget);
    }

    bool deliver(size_t budget = size_t.max)
    {
        while (_done_head && budget)
        {
            UsbTransfer* xfer = _done_head;
            _done_head = xfer.next;
            if (!_done_head)
                _done_tail = null;
            xfer.next = null;
            if (xfer.callback)
                xfer.callback(*xfer);
            --budget;
        }
        return _done_head !is null;
    }

    void close()
    {
        static if (Hw.host)
            on_disconnect();
        device_stop();
        _host_present = false;
        deliver();
        role = UsbRole.none;
    }


    static if (Hw.host)
    {
        enum EnumState : ubyte
        {
            idle,
            debounce,
            resetting,
            device_head,
            set_address,
            recover,
            device_full,
            config_head,
            config_full,
            languages,
            string_,
            configuring,
            selecting,
        }

        struct PeerState
        {
            Page* config;
            char[] text;
            ubyte[3] text_len;
            UsbEndpoints eps;
            uint alt_selected;      // interfaces below 32 running a nonzero alternate setting
            ushort generation;
            ubyte[18] device;
            ubyte configuration;
            ubyte address;
            ubyte max_packet_0;
            UsbSpeed speed;
            bool attached;
        }

        bool next_wakeup(out MonoTime when) const
        {
            if (_enum_state != EnumState.debounce && _enum_state != EnumState.recover)
                return false;
            when = _wait_until;
            return true;
        }

        void on_connect(UsbSpeed speed)
        {
            _speed = speed;
            _enum_state = EnumState.debounce;
            _wait_until = getTime() + 100.msecs;
        }

        void on_reset_done(UsbSpeed speed)
        {
            if (_enum_state != EnumState.resetting)
                return;
            _speed = speed;
            _max_packet_0 = speed == UsbSpeed.low ? 8 : 64;
            enum_request(0, UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.device << 8, 0, 8), EnumState.device_head);
        }

        void on_disconnect()
        {
            _enum_state = EnumState.idle;
            foreach (ubyte i; 0 .. max_peers)
                if (_peers[i].attached)
                    detach(i);
                else
                    drop_descriptors(_peers[i]);
        }

        PeerState* peer(UsbPeer p)
        {
            if (p.slot >= max_peers)
                return null;
            PeerState* s = &_peers[p.slot];
            return s.attached && s.generation == p.generation ? s : null;
        }

        const(ubyte)[] device_descriptor(UsbPeer p)
        {
            PeerState* s = peer(p);
            return s ? s.device[] : null;
        }

        const(ubyte)[] config_descriptor(UsbPeer p)
        {
            PeerState* s = peer(p);
            return s ? cast(const(ubyte)[])s.config.data : null;
        }

        const(char)[] peer_string(UsbPeer p, UsbPeerString which)
        {
            PeerState* s = peer(p);
            if (!s)
                return null;
            size_t at = 0;
            foreach (i; 0 .. which)
                at += s.text_len[i];
            return s.text[at .. at + s.text_len[which]];
        }

        const(ubyte)[] peer_path(UsbPeer p)
        {
            PeerState* s = peer(p);
            return s ? (&port)[0 .. 1] : null;
        }

        bool submit_control(UsbPeer p, ref UsbTransfer xfer)
        {
            PeerState* s = peer(p);
            if (!s || xfer.endpoint != 0)
                return false;
            Hw.control(port, s.address, s.max_packet_0, &xfer);
            return true;
        }

        bool set_configuration(UsbPeer p, ubyte value)
        {
            PeerState* s = peer(p);
            if (!s || _enum_state != EnumState.idle)
                return false;
            _enum_peer = p.slot;
            enum_request(s.address, UsbSetup(0, UsbRequest.set_configuration, value, 0, 0), EnumState.configuring);
            return true;
        }

        // Only the cached configuration's interfaces can be claimed.
        bool claim_interface(UsbPeer p, ubyte interface_, ubyte alt)
        {
            PeerState* s = peer(p);
            if (!s || !s.configuration || s.configuration != (cast(const(ubyte)[])s.config.data)[5])
                return false;
            bool select = alt != 0 || (interface_ < 32 && (s.alt_selected & (1u << interface_)));
            if (select && _enum_state != EnumState.idle)
                return false;
            close_endpoints(s.eps, interface_, UsbTransfer.Status.cancelled);
            if (!s.attached || !open_endpoints(s.eps, cast(const(ubyte)[])s.config.data, interface_, alt))
                return false;
            if (select)
            {
                _enum_peer = p.slot;
                enum_request(s.address, UsbSetup(UsbRequestType.interface_, UsbRequest.set_interface, alt, interface_, 0), EnumState.selecting);
            }
            return true;
        }
    }

    void release_interface(UsbPeer p, ubyte interface_)
    {
        if (UsbEndpoints* eps = endpoints(p))
            close_endpoints(*eps, interface_, UsbTransfer.Status.cancelled, role == UsbRole.device);
    }

    bool submit(UsbPeer p, ref UsbTransfer xfer)
    {
        static if (Hw.host)
            if (xfer.endpoint == 0)
                return submit_control(p, xfer);
        UsbEndpoint* ep = endpoint(p, xfer.endpoint);
        if (!ep || !ep.open || ep.type == UsbTransferType.isochronous)
            return false;
        xfer.next = null;
        if (ep.tail)
            ep.tail.next = &xfer;
        else
            ep.head = &xfer;
        ep.tail = &xfer;
        Hw.kick(port, p.slot, xfer.endpoint);
        return true;
    }

    // The backend drops any progress it made on a cancelled head.
    bool cancel_data(UsbPeer p, UsbTransfer* xfer)
    {
        UsbEndpoint* ep = endpoint(p, xfer.endpoint);
        if (!ep)
            return false;
        UsbTransfer* prev;
        for (UsbTransfer* t = ep.head; t; prev = t, t = t.next)
        {
            if (t !is xfer)
                continue;
            if (prev)
                prev.next = t.next;
            else
            {
                ep.head = t.next;
                ep.progress = 0;
            }
            if (ep.tail is t)
                ep.tail = prev;
            complete(t, UsbTransfer.Status.cancelled);
            return true;
        }
        return false;
    }

    // null for a stale peer
    UsbEndpoints* endpoints(UsbPeer p)
    {
        static if (Hw.host)
            if (role == UsbRole.host)
            {
                PeerState* s = peer(p);
                return s ? &s.eps : null;
            }
        return p.generation == _generation ? &_eps : null;
    }

    UsbEndpoint* endpoint(UsbPeer p, ubyte address)
        => endpoint_of(endpoints(p), address);

    // For the backend: the slot's current peer, whichever that is.
    UsbEndpoint* endpoint_at(ubyte slot, ubyte address)
    {
        static if (Hw.host)
            if (role == UsbRole.host)
                return slot < max_peers && _peers[slot].attached ? endpoint_of(&_peers[slot].eps, address) : null;
        return endpoint_of(&_eps, address);
    }

    static UsbEndpoint* endpoint_of(UsbEndpoints* eps, ubyte address) pure
    {
        ubyte n = address & 0x0F;
        return eps && n && n <= Hw.endpoints ? &(*eps)[n - 1][address >> 7] : null;
    }

    void ep_done(UsbEndpoint* ep, UsbTransfer.Status status)
    {
        UsbTransfer* x = ep.head;
        ep.head = x.next;
        if (!ep.head)
            ep.tail = null;
        ep.progress = 0;
        complete(x, status);
    }


    bool device_start(const(UsbIdentity)* identity)
    {
        _identity = identity;
        _started = true;
        _address = 0;
        _configuration = 0;
        if (_host_present)
            device_event(UsbEvent.connected);
        return true;
    }

    void device_stop()
    {
        if (_started && _host_present)
            end_session();
        _started = false;
        _identity = null;
    }

    ubyte address() const pure
        => _address;

    bool started() const pure
        => _started;

    UsbPeer host_peer() const pure
        => UsbPeer(port, 0, _generation);

    void on_host_present()
    {
        _host_present = true;
        if (_started)
            device_event(UsbEvent.connected);
    }

    void on_host_gone()
    {
        _host_present = false;
        if (_started)
            end_session();
    }

    void end_session()
    {
        close_endpoints(_eps, -1, UsbTransfer.Status.gone);
        if (role == UsbRole.none)
            return;
        _address = 0;
        _configuration = 0;
        _setup_pending = false;
        UsbPeer gone = host_peer();
        _generation = new_generation();
        device_event(UsbEvent.disconnected, gone);
    }

    void on_bus_reset()
    {
        close_endpoints(_eps, -1, UsbTransfer.Status.cancelled);
        if (role == UsbRole.none)
            return;
        _address = 0;
        _pending_address = 0;
        _setup_pending = false;
        bool was_configured = _configuration != 0;
        _configuration = 0;
        if (was_configured)
            device_event(UsbEvent.configured);
        device_event(UsbEvent.reset);
    }

    // Also for a controller that takes SET_CONFIGURATION in silicon and reports it.
    void on_configured(ubyte value)
    {
        _configuration = value;
        close_endpoints(_eps, -1, UsbTransfer.Status.cancelled);
        if (role == UsbRole.none)
            return;
        static if (Hw.gadget)
            open_endpoints(_eps, value ? configuration_tree(value) : null, -1, 0);
        else static if (!Hw.host)
            foreach (ref pair; _eps)
                foreach (ref ep; pair)
                    ep = UsbEndpoint(type: UsbTransferType.bulk, interface_: Hw.interface_, open: true);
        device_event(UsbEvent.configured);
    }

    static if (Hw.gadget)
    {
        // data is lent for the call.
        void on_setup(UsbSetup setup, Page* data)
        {
            _setup_pending = true;
            if ((setup.request_type & UsbRequestType.type_mask) == UsbRequestType.standard && standard_request(setup))
                return;
            UsbEventInfo info;
            info.peer = host_peer();
            info.role = UsbRole.device;
            info.setup = setup;
            info.data = data;
            callback(context, UsbEvent.setup, info);
        }

        // Takes data whether or not the reply is accepted.
        bool setup_reply(UsbPeer p, Page* data, bool stall)
        {
            scope(exit) if (data) page_free(data);
            if (!_setup_pending || p.generation != _generation)
                return false;
            reply(data ? data.data : null, stall);
            return true;
        }
    }

private:
    UsbTransfer* _done_head;
    UsbTransfer* _done_tail;
    const(UsbIdentity)* _identity;
    UsbEndpoints _eps;
    ubyte _address;
    ubyte _pending_address;
    ubyte _configuration;
    ushort _generation;
    bool _started;
    bool _host_present;
    bool _setup_pending;

    void device_event(UsbEvent event)
        => device_event(event, host_peer());

    void device_event(UsbEvent event, UsbPeer peer)
    {
        UsbEventInfo info;
        info.peer = peer;
        info.role = UsbRole.device;
        info.speed = UsbSpeed.full;
        info.configuration = _configuration;
        callback(context, event, info);
    }

    void close_endpoints(ref UsbEndpoints eps, int interface_, UsbTransfer.Status status, bool stay_open = false)
    {
        foreach (n, ref pair; eps)
        {
            foreach (d, ref ep; pair)
            {
                if (!ep.open || (interface_ >= 0 && ep.interface_ != interface_))
                    continue;
                static if (__traits(hasMember, Hw, "ep_close"))
                    Hw.ep_close(port, cast(ubyte)(n + 1 | d << 7));
                while (ep.head)
                    ep_done(&ep, status);
                if (!stay_open)
                    ep = UsbEndpoint.init;
            }
        }
        deliver();
    }

    // interface_ < 0 opens every interface's alt setting; false when the configuration has no such setting.
    static bool open_endpoints(ref UsbEndpoints eps, const(ubyte)[] config, int interface_, ubyte alt)
    {
        bool found, selected;
        ubyte current;
        for (UsbDescriptors d = UsbDescriptors(config); !d.empty; d.popFront())
        {
            const(ubyte)[] b = d.front;
            if (d.type == UsbDescriptorType.interface_ && b.length >= 9)
            {
                selected = (interface_ < 0 || b[2] == interface_) && b[3] == alt;
                current = b[2];
                found |= selected;
            }
            else if (selected && d.type == UsbDescriptorType.endpoint && b.length >= 7 && (b[2] & 0x0F) - 1u < Hw.endpoints)
            {
                UsbEndpoint* ep = &eps[(b[2] & 0x0F) - 1][b[2] >> 7];
                ep.max_packet = (b[4] | b[5] << 8) & 0x7FF;
                ep.type = cast(UsbTransferType)(b[3] & 3);
                ep.interface_ = current;
                ep.interval = b[6];
                ep.open = true;
            }
        }
        return found;
    }

    static if (Hw.host)
    {
        MonoTime _wait_until;
        UsbTransfer _enum_xfer;
        PeerState[max_peers] _peers;
        ushort _language;
        EnumState _enum_state;
        UsbSpeed _speed;
        ubyte _max_packet_0;
        ubyte _enum_peer;
        ubyte _last_address;
        ubyte _string_index;

        void host_service()
        {
            if (_enum_state != EnumState.debounce && _enum_state != EnumState.recover)
                return;
            if (getTime() < _wait_until)
                return;
            if (_enum_state == EnumState.debounce)
            {
                _enum_state = EnumState.resetting;
                Hw.bus_reset(port);
            }
            else
                enum_request(_peers[_enum_peer].address, UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.device << 8, 0, 18), EnumState.device_full);
        }

        void enum_request(ubyte address, UsbSetup setup, EnumState next)
        {
            _enum_state = next;
            _enum_xfer = UsbTransfer.init;
            _enum_xfer.setup = setup;
            if (setup.is_in && setup.length)
            {
                _enum_xfer.page = page_alloc(setup.length);
                if (!_enum_xfer.page)
                    return enum_failed();
            }
            _enum_xfer.user_data = &this;
            _enum_xfer.callback = &enum_step;
            _enum_xfer.status = UsbTransfer.Status.pending;
            Hw.control(port, address, address == 0 ? _max_packet_0 : _peers[_enum_peer].max_packet_0, &_enum_xfer);
        }

        static void enum_step(ref UsbTransfer xfer)
        {
            (cast(UsbPortCore*)xfer.user_data).enum_advance(xfer);
        }

        void enum_advance(ref UsbTransfer xfer)
        {
            Page* page = xfer.page;
            xfer.page = null;
            scope(exit) if (page) page_free(page);
            if (_enum_state == EnumState.idle || _enum_state == EnumState.debounce || _enum_state == EnumState.resetting || _enum_state == EnumState.recover)
                return;
            if (xfer.status != UsbTransfer.Status.complete)
            {
                if (_enum_state == EnumState.configuring)
                {
                    _enum_state = EnumState.idle;
                    return;
                }
                if (_enum_state == EnumState.selecting)
                {
                    PeerState* s = &_peers[_enum_peer];
                    ubyte interface_ = cast(ubyte)xfer.setup.index;
                    close_endpoints(s.eps, interface_, UsbTransfer.Status.cancelled);
                    if (!s.attached)
                        return;
                    open_endpoints(s.eps, cast(const(ubyte)[])s.config.data, interface_, 0);
                    return interface_selected(interface_, 0);
                }
                if (_enum_state == EnumState.string_ || _enum_state == EnumState.languages)
                    return next_string(true);
                return enum_failed();
            }

            PeerState* s = &_peers[_enum_peer];
            const(ubyte)[] got = page ? cast(const(ubyte)[])page.data : null;
            final switch (_enum_state)
            {
                case EnumState.idle, EnumState.debounce, EnumState.resetting, EnumState.recover:
                    assert(false);

                case EnumState.device_head:
                    if (got.length < 8)
                        return enum_failed();
                    ubyte slot = free_slot();
                    if (slot == ubyte.max)
                        return enum_failed();
                    _enum_peer = slot;
                    s = &_peers[slot];
                    *s = PeerState.init;
                    s.generation = new_generation();
                    s.max_packet_0 = _max_packet_0 = got[7];
                    s.speed = _speed;
                    s.address = _last_address = _last_address == 127 ? 1 : cast(ubyte)(_last_address + 1);
                    return enum_request(0, UsbSetup(0, UsbRequest.set_address, s.address, 0, 0), EnumState.set_address);

                case EnumState.set_address:
                    _enum_state = EnumState.recover;
                    _wait_until = getTime() + 2.msecs;
                    return;

                case EnumState.device_full:
                    UsbDeviceDescriptor dd;
                    if (!usb_parse_device_descriptor(got, dd))
                        return enum_failed();
                    s.device[] = got[0 .. 18];
                    return enum_request(s.address, UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.configuration << 8, 0, 9), EnumState.config_head);

                case EnumState.config_head:
                    if (got.length < 9 || got[1] != UsbDescriptorType.configuration)
                        return enum_failed();
                    ushort total = cast(ushort)(got[2] | got[3] << 8);
                    if (total < 9)
                        return enum_failed();
                    return enum_request(s.address, UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.configuration << 8, 0, total), EnumState.config_full);

                case EnumState.config_full:
                    s.config = page;
                    page = null;
                    if (s.device[14] == 0 && s.device[15] == 0 && s.device[16] == 0)
                        return attach(_enum_peer);
                    return enum_request(s.address, UsbSetup(usb_dir_in, UsbRequest.get_descriptor, UsbDescriptorType.string_ << 8, 0, 255), EnumState.languages);

                case EnumState.languages:
                    _language = got.length >= 4 ? cast(ushort)(got[2] | got[3] << 8) : 0x0409;
                    _string_index = 0;
                    return next_string(false);

                case EnumState.string_:
                    store_string(got);
                    return next_string(false);

                case EnumState.configuring:
                    _enum_state = EnumState.idle;
                    close_endpoints(s.eps, -1, UsbTransfer.Status.cancelled);
                    if (!s.attached)
                        return;
                    s.configuration = cast(ubyte)xfer.setup.value;
                    s.alt_selected = 0;
                    UsbEventInfo info;
                    info.peer = UsbPeer(port, _enum_peer, s.generation);
                    info.role = UsbRole.host;
                    info.configuration = cast(ubyte)xfer.setup.value;
                    callback(context, UsbEvent.configured, info);
                    return;

                case EnumState.selecting:
                    return interface_selected(cast(ubyte)xfer.setup.index, cast(ubyte)xfer.setup.value);
            }
        }

        void interface_selected(ubyte interface_, ubyte alt)
        {
            _enum_state = EnumState.idle;
            if (interface_ < 32)
            {
                if (alt)
                    _peers[_enum_peer].alt_selected |= 1u << interface_;
                else
                    _peers[_enum_peer].alt_selected &= ~(1u << interface_);
            }
            UsbEventInfo info;
            info.peer = UsbPeer(port, _enum_peer, _peers[_enum_peer].generation);
            info.role = UsbRole.host;
            info.configuration = _peers[_enum_peer].configuration;
            info.interface_ = interface_;
            info.alt = alt;
            callback(context, UsbEvent.interface_changed, info);
        }

        void next_string(bool failed)
        {
            PeerState* s = &_peers[_enum_peer];
            if (failed && _enum_state == EnumState.string_)
                ++_string_index;
            while (_string_index < 3 && s.device[14 + _string_index] == 0)
                ++_string_index;
            if (_string_index >= 3)
                return attach(_enum_peer);
            enum_request(s.address, UsbSetup(usb_dir_in, UsbRequest.get_descriptor, cast(ushort)(UsbDescriptorType.string_ << 8 | s.device[14 + _string_index]), _language, 255), EnumState.string_);
        }

        void store_string(const(ubyte)[] desc)
        {
            PeerState* s = &_peers[_enum_peer];
            ubyte which = _string_index++;
            if (desc.length < 2 || desc[1] != UsbDescriptorType.string_)
                return;
            size_t units = (desc.length < desc[0] ? desc.length : desc[0]) / 2 - 1;
            wchar[127] utf16 = void;
            foreach (i; 0 .. units)
                utf16[i] = cast(wchar)(desc[2 + i * 2] | desc[3 + i * 2] << 8);
            char[381] utf8 = void;
            size_t len = uni_convert(utf16[0 .. units], utf8[]);
            if (len > ubyte.max)
                len = ubyte.max;
            size_t at = s.text.length;
            char[] grown = cast(char[])realloc(s.text, at + len);
            if (!grown && len)
                return;
            s.text = grown;
            s.text[at .. at + len] = utf8[0 .. len];
            s.text_len[which] = cast(ubyte)len;
        }

        void attach(ubyte slot)
        {
            _enum_state = EnumState.idle;
            PeerState* s = &_peers[slot];
            s.attached = true;
            UsbEventInfo info;
            info.peer = UsbPeer(port, slot, s.generation);
            info.role = UsbRole.host;
            info.speed = s.speed;
            callback(context, UsbEvent.attached, info);
        }

        void detach(ubyte slot)
        {
            PeerState* s = &_peers[slot];
            UsbEventInfo info;
            info.peer = UsbPeer(port, slot, s.generation);
            info.role = UsbRole.host;
            s.attached = false;
            close_endpoints(s.eps, -1, UsbTransfer.Status.gone);
            drop_descriptors(*s);
            if (role == UsbRole.none)
                return; // a callback closed the port
            callback(context, UsbEvent.detached, info);
        }

        static void drop_descriptors(ref PeerState s)
        {
            if (s.config)
                page_free(s.config);
            free(s.text);
            s.config = null;
            s.text = null;
        }

        void enum_failed()
        {
            _enum_state = EnumState.idle;
            drop_descriptors(_peers[_enum_peer]);
            UsbEventInfo info;
            info.role = UsbRole.host;
            info.speed = _speed;
            callback(context, UsbEvent.attach_failed, info);
        }

        ubyte free_slot() const
        {
            foreach (ubyte i; 0 .. max_peers)
                if (!_peers[i].attached)
                    return i;
            return ubyte.max;
        }
    }

    static if (Hw.gadget)
    {
        ubyte[256] _scratch;

        void reply(const(void)[] data, bool stall)
        {
            _setup_pending = false;
            Hw.ep0_reply(port, data, stall);
            if (_pending_address && !stall)
                _address = _pending_address;
            _pending_address = 0;
        }

        bool standard_request(UsbSetup setup)
        {
            const(UsbIdentity)* id = _identity;
            if (!id)
                return false;
            ubyte recipient = setup.request_type & UsbRequestType.recipient_mask;
            switch (setup.request)
            {
                case UsbRequest.get_descriptor:
                    ubyte index = cast(ubyte)setup.value;
                    switch (setup.value >> 8)
                    {
                        case UsbDescriptorType.device:
                            reply(trim(id.device, setup.length), false);
                            return true;
                        case UsbDescriptorType.configuration:
                            if (index >= id.configurations.length)
                                break;
                            reply(trim(id.configurations[index], setup.length), false);
                            return true;
                        case UsbDescriptorType.string_:
                            if (index == 0)
                            {
                                _scratch[0] = 4;
                                _scratch[1] = UsbDescriptorType.string_;
                                _scratch[2] = cast(ubyte)id.language;
                                _scratch[3] = cast(ubyte)(id.language >> 8);
                                reply(trim(_scratch[0 .. 4], setup.length), false);
                                return true;
                            }
                            if (index > id.strings.length)
                                break;
                            wchar[126] utf16 = void;
                            size_t units = uni_convert(id.strings[index - 1], utf16[]);
                            _scratch[0] = cast(ubyte)(2 + units * 2);
                            _scratch[1] = UsbDescriptorType.string_;
                            foreach (i; 0 .. units)
                            {
                                _scratch[2 + i * 2] = cast(ubyte)utf16[i];
                                _scratch[3 + i * 2] = cast(ubyte)(utf16[i] >> 8);
                            }
                            reply(trim(_scratch[0 .. 2 + units * 2], setup.length), false);
                            return true;
                        default:
                            break;
                    }
                    reply(null, true);
                    return true;

                case UsbRequest.set_address:
                    _pending_address = cast(ubyte)(setup.value & 0x7F);
                    reply(null, false);
                    return true;

                case UsbRequest.get_configuration:
                    _scratch[0] = _configuration;
                    reply(_scratch[0 .. 1], false);
                    return true;

                case UsbRequest.set_configuration:
                    ubyte value = cast(ubyte)setup.value;
                    if (value != 0 && !configuration_tree(value))
                    {
                        reply(null, true);
                        return true;
                    }
                    on_configured(value);
                    reply(null, false);
                    return true;

                case UsbRequest.get_status:
                    _scratch[0 .. 2] = 0;
                    reply(_scratch[0 .. 2], false);
                    return true;

                case UsbRequest.set_interface:
                    if (recipient != UsbRequestType.interface_ || _configuration == 0)
                        break;
                    const(ubyte)[] tree = configuration_tree(_configuration);
                    if (!has_alt(tree, cast(ubyte)setup.index, cast(ubyte)setup.value))
                    {
                        reply(null, true);
                        return true;
                    }
                    close_endpoints(_eps, setup.index, UsbTransfer.Status.cancelled);
                    if (role == UsbRole.none)
                        return true;
                    open_endpoints(_eps, tree, cast(ubyte)setup.index, cast(ubyte)setup.value);
                    reply(null, false);
                    UsbEventInfo info;
                    info.peer = host_peer();
                    info.role = UsbRole.device;
                    info.configuration = _configuration;
                    info.interface_ = cast(ubyte)setup.index;
                    info.alt = cast(ubyte)setup.value;
                    callback(context, UsbEvent.interface_changed, info);
                    return true;

                default:
                    break;
            }
            return false;
        }

        const(ubyte)[] configuration_tree(ubyte value) const
        {
            foreach (c; _identity.configurations)
                if (c.length >= 9 && c[5] == value)
                    return c;
            return null;
        }

        static bool has_alt(const(ubyte)[] config, ubyte interface_, ubyte alt)
        {
            for (UsbDescriptors d = UsbDescriptors(config); !d.empty; d.popFront())
                if (d.type == UsbDescriptorType.interface_ && d.front.length >= 9 && d.front[2] == interface_ && d.front[3] == alt)
                    return true;
            return false;
        }

        static const(ubyte)[] trim(const(ubyte)[] data, ushort length) pure
            => data.length > length ? data[0 .. length] : data;
    }
}
