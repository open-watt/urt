// A bare Wi-Fi radio on the low-level half of libwifi.a.
//
// The linker takes a file from libwifi.a only for symbols nobody else defines. This module defines every symbol
// the low-level files need from the station and access point files, so none of those are linked.
// The library's task only pauses between events, so the main loop can call the library's functions directly.
// What the library reports from its task or an interrupt waits here for advance().
module urt.driver.bl808_m0.wifi_radio;

version (BL808_M0):
version (WifiMacOwn):

import urt.driver.bl808_m0.bl_ops : wifi_set_ready_callback, wifi_signal_ready;
import urt.driver.bl808_m0.wifi;
import urt.driver.bl808_m0.wifi_lmac;
import urt.driver.bl808_m0.wifi_wpa : wpa_funcs;
import urt.driver.riscv.csr : irq_disable, irq_enable;
import urt.driver.vendor_tasks : service_tasks, task_notify;
import urt.driver.wifi : WifiApi, WifiBandwidth, WifiReadyCallback, WifiScanConfig;
import urt.driver.wifi_radio;
import urt.driver.wpa.frame;
import urt.driver.wpa.ht : Ability, ht_no_power_save, ht_short_guard_20;
import urt.driver.wpa.rates : RateChoice;
import urt.mem.alloc : alloc, free;
import urt.time;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:


enum uint num_wifi = 1;
enum wifi_api = WifiApi.radio;
enum ubyte wifi_max_aps = WifiRadio.access_points;
enum ubyte wifi_max_ap_clients = WifiRadio.clients;
enum ubyte wifi_default_ap_clients = WifiRadio.default_clients;
enum bool wifi_supports_apsta = true;
enum ubyte wifi_max_aps_beside_sta = wifi_max_aps;
enum wifi_has_four_address = true;
enum bool wifi_ap_follows_sta_channel = true;

static assert(check_radio!WifiRadio);

void wifi_hw_set_ready_callback(WifiReadyCallback callback)
{
    wifi_set_ready_callback(callback);
}

ref WifiRadio wifi_radio(uint)
    => _radio;

// Trial: 0 pauses without a word, 1 holds data back, 2 also reserves the channel.
__gshared uint pause_mode = 2;
__gshared uint pause_control = 1 << 28;     // leaves the duration in the frame alone
__gshared uint pause_queue = 3;             // ahead of data, which is in 0
__gshared uint pause_drain = 0;             // waits until the data is out
struct Seen
{
    uint rate, more, count, retries;
}
__gshared Seen[12] seen;                    // large frames that came in, by rate
__gshared uint[4] pause_counts;             // asked, reserved, no buffer, refused
__gshared uint[2] pause_late;               // ran out waiting for the main loop, or for the air
__gshared uint[16] pause_loop;              // wait for the main loop, about 1 ms each
private __gshared uint _pause_length, _pause_asked;
private __gshared void function() nothrow @nogc _paused;
private __gshared bool _holding, _pause_wanted, _reserved;
__gshared uint release_air = 1, released;    // tells waiting stations that the pause is over

bool wifi_in_use()
{
    if (!_radio._open)
        return false;
    if (_radio._scanning || _radio._step_count)
        return true;
    foreach (ref link; _radio._links)
        if (link.raised || link.joined)
            return true;
    return false;
}

/// For the radio that shares the receiver, from its interrupt. Calls back once other stations know to wait, which
/// can take longer than the caller wants to.
void wifi_pause(uint microseconds, void function() nothrow @nogc paused)
{
    ++pause_counts[0];
    _pause_length = microseconds;
    _pause_asked = volatileLoad(cast(uint*)0x2c000040);
    _paused = paused;
    _holding = pause_mode != 0;
    _pause_wanted = true;
    wifi_signal_ready();
}

/// The caller went ahead without the callback.
void wifi_pause_expired()
{
    ++pause_late[_pause_wanted ? 0 : 1];
    _pause_wanted = false;
}

void wifi_resume()
{
    _holding = _pause_wanted = false;
    wifi_signal_ready();
}

struct WifiRadio
{
nothrow @nogc:

    // They share one of the library's two interfaces, and its four slots for group keys.
    enum uint access_points = 2;
    enum uint peers = NX_REMOTE_STA_MAX;
    enum uint transmit_slots = 64;
    enum uint receive_items = 32;
    enum ubyte streams = 1;
    enum ubyte clients = NX_REMOTE_STA_MAX;
    enum ubyte default_clients = NX_REMOTE_STA_MAX;
    enum byte noise_floor = -95;

    bool running;
    string error;
    uint held;

    bool open(ref const RadioSettings settings, RadioEvents events)
    {
        _settings = settings;
        _events = events;
        return true;
    }

    ubyte[6] address(uint link, LinkKind kind) const
    {
        ubyte[6] mac = _default_mac;
        if (kind == LinkKind.access_point)
            mac[5] ^= 1 + link - first_ap;      // within own_address_bits
        return mac;
    }

    bool start()
    {
        clear();
        error = null;
        if (!library_acquire(LibraryUser.wifi))
            return false;
        _open = running = true;
        return true;
    }

    void stop()
    {
        if (!_open || _closing)
            return;
        running = false;
        _closing = true;
        _deadline = getTime() + seconds(2);
        stop_scan();
        foreach (ubyte link; 0 .. link_count)
            if (_links[link].raised)
                lower_link(link);
        foreach (ref peer; _peers)
            if (peer.used)
                push(Step(Do.remove_peer, peer.link, peer.mac));
        foreach (ubyte link; 0 .. link_count)
            push(Step(Do.leave_channel, link));
        push(Step(Do.idle));
        foreach (ubyte link; 0 .. link_count)
            push(Step(Do.remove_interface, link));
        push(Step(Do.close));
    }

    bool settled() const
        => !_open;

    uint advance()
    {
        if (!_open)
            return 100;
        foreach (_; 0 .. 8)
        {
            bl_irq_bottomhalf(&_bl_hw);
            if (_messages)
                task_notify(_wifi_task);
            _messages = false;
            service_tasks();
            const moved = run_steps();
            if (!_open)
                return 100;
            if (!moved && !_messages)
                break;
        }
        if (_closing)
        {
            if (getTime() > _deadline)
                close();
            return 1;
        }
        update_rx_filter(_links[monitor].raised, _shared);
        release_reservation();
        pump();
        reserve_pause();
        report_sent();
        deliver();
        if (_links[station].beacons_lost)
        {
            _links[station].beacons_lost = false;
            _events.beacons_lost(station);
        }
        if (_scan_ended && !_scanning)
        {
            _scan_ended = false;
            _events.scan_done(!_scan_failed);
        }
        return _step_count || _scanning || _first != none ? 10 : 100;
    }

    bool unfinished() const
        => _arrived_count != 0 || _done != none;

    void prepare() {}

    // One stream at 20 MHz. The library can't bundle the frames it sends, only take those of others.
    Ability ability() const
    {
        Ability own;
        own.wmm = own.ht = true;
        own.ht_caps = ht_no_power_save | 0x100;     // takes STBC of one stream
        own.ht_rates[0] = 0xff;
        return own;
    }

    void set_power(int dbm)
    {
        _settings.power = dbm;
        foreach (ref l; _links)
            if (l.joined && l.kind != LinkKind.monitor)
                apply_power(l);
    }

    // The library's own interrupt handlers clear and arm the interrupts.
    void acknowledge() {}
    void arm() {}
    void mute() {}

    void create_link(uint link, LinkKind kind, ref const ubyte[6] mac)
    {
        _links[link] = Link.init;
        _links[link].kind = kind;
        _links[link].mac = mac;
        if (kind != LinkKind.monitor)
            push(Step(Do.add_interface, cast(ubyte)link));
    }

    void start_link(uint link, ref const LinkSettings settings)
    {
        Link* l = &_links[link];
        l.number = settings.number;
        l.limit = settings.limit;
        l.interval = settings.interval;
        const ubyte n = cast(ubyte)link;
        push(Step(Do.join_channel, n));
        if (l.kind == LinkKind.access_point)
            push_network(n);
        push(Step(Do.idle));
        push(Step(Do.link_started, n));
    }

    void stop_link(uint link)
    {
        push(Step(Do.leave_channel, cast(ubyte)link));
        push(Step(Do.idle));
        push(Step(Do.link_stopped, cast(ubyte)link));
    }

    void raise_link(uint link, uint id, ref const ubyte[6] bssid)
    {
        Link* l = &_links[link];
        l.raised = true;
        l.id = cast(ushort)id;
        if (l.kind == LinkKind.monitor)
            return;
        if (l.kind == LinkKind.access_point)
            push(Step(Do.change_beacon, cast(ubyte)link));
        push(Step(Do.activate, cast(ubyte)link));
    }

    void lower_link(uint link)
    {
        Link* l = &_links[link];
        l.raised = false;
        l.group_keyed = false;
        if (l.kind == LinkKind.monitor)
            return;
        push(Step(Do.deactivate, cast(ubyte)link));
        drop_frames((ref const Frame frame) => frame.link == link && frame.to != nobody);
    }

    void set_beacon(uint link, scope const(ubyte)[] frame, size_t tim)
    {
        Link* l = &_links[link];
        if (frame.length > l.beacon.length)
            return;
        l.beacon[0 .. frame.length] = frame;
        l.beacon_length = cast(ushort)frame.length;
        l.tim = cast(ushort)tim;
        foreach (i; 0 .. _step_count)
        {
            const step = &_steps[(_step_first + i) % $];
            if (step.what == Do.change_beacon && step.link == link)
                return;
        }
        if (l.raised)
            push(Step(Do.change_beacon, cast(ubyte)link));
    }

    void add_peer(uint link, ref const ubyte[6] mac)
    {
        push(Step(Do.add_peer, cast(ubyte)link, mac));
    }

    void remove_peer(uint link, ref const ubyte[6] mac)
    {
        push(Step(Do.remove_peer, cast(ubyte)link, mac));
    }

    void set_peer(uint link, ref const ubyte[6] mac, uint id, uint, scope const(ubyte)[] rates, ref const Ability ability, WifiBandwidth, bool)
    {
        const number = find_peer(link, mac);
        if (number == none)
            return;
        // The traffic map goes by the client's own id, and a station is not in one.
        _peers[number].id = cast(ushort)id;
        sta_info_tab[number].aid = cast(ushort)id;
        _peers[number].wmm = ability.wmm;
        _peers[number].short_guard = (ability.ht_caps & ht_short_guard_20) != 0;
        _peers[number].rates.start(rates, ability.ht ? ability.ht_rates[0] : 0);
    }

    void authorise(uint, ref const ubyte[6]) {}

    bool install_key(uint link, ref const ubyte[6] mac, uint key_index, bool group, scope const(ubyte)[] key)
    {
        Link* l = &_links[link];
        KeyRequest request;
        if (key.length != 16 || key_index > 3 || l.vif == none)
            return false;
        request.index = cast(ubyte)key_index;
        request.length = 16;
        request.key[0 .. 16] = key;
        request.cipher = KeyRequest.ccmp;
        request.vif = l.vif;
        if (group)
        {
            request.sta = no_station;
            if (l.kind == LinkKind.access_point)
                request.index = cast(ubyte)((link - first_ap) * 2 | key_index & 1);
            const slot = mm_sec_machwkey_wr(&request);
            if (l.kind == LinkKind.access_point)
            {
                l.group_slot = slot;
                l.group_index = cast(ubyte)key_index;
                l.group_number = 0;
                l.group_keyed = true;
            }
            return true;
        }
        const number = find_peer(link, mac);
        if (number == none)
            return false;
        request.sta = number;
        request.pairwise = true;
        mm_sec_machwkey_wr(&request);
        _peers[number].packet_number = 0;
        _peers[number].keyed = true;
        return true;
    }

    int transmit(uint link, scope const(ubyte)[] frame, Encapsulation type, bool plain, uint tid)
    {
        const l = &_links[link];
        if (!running || !l.joined || _free == none)
            return -1;
        ubyte to = nobody;
        final switch (type)
        {
            case Encapsulation.raw:
            case Encapsulation.management:
                if (frame.length < management_header || frame.length > management_max)
                    return -1;
                break;
            case Encapsulation.native:
                const length = data_header_length(frame);
                if (!length || frame.length - length > payload_max)
                    return -1;
                to = destination(link, frame[4 .. 10]);
                break;
            case Encapsulation.ethernet:
                if (frame.length < 14 || frame.length - 14 > payload_max)
                    return -1;
                to = destination(link, frame[0 .. 6]);
                break;
        }
        const data = type == Encapsulation.native || type == Encapsulation.ethernet;
        if (data && (to == nobody || (is_asleep(link, to) && waiting(link, to) >= sleeping_max)))
            return -1;
        ubyte[] copy = cast(ubyte[])alloc(frame.length);
        if (!copy)
            return -1;
        copy[] = frame[];

        const slot = _free;
        Frame* f = &_frames[slot];
        _free = f.next;
        *f = Frame(copy, none, cast(ubyte)link, to, type, State.waiting, plain, false, tid < no_tid ? cast(ubyte)tid : no_tid);
        append(_first, _last, slot);
        ++_pending;
        pump();
        return slot;
    }

    uint transmit_pending() const
        => _pending;

    void describe(uint item, ref Received info)
    {
        info = _items[item].info;
    }

    void header(uint item, ref ubyte[32] dst)
    {
        const data = _items[item].data;
        const length = data.length < dst.length ? data.length : dst.length;
        dst[0 .. length] = data[0 .. length];
        dst[length .. $] = 0;
    }

    void unpack(uint item, scope void delegate(const(ubyte)[] packet) nothrow @nogc take)
    {
        Item* i = _items[item];
        if (i.info.raw)
            take(i.data);
        else if (i.bundle)
        {
            ubyte[] rest = i.data[i.payload .. $];
            while (const packet = next_packet(rest))
                take(packet);
        }
        else if (const packet = to_ethernet(i.data, i.payload))
            take(packet);
        recycle(item);
    }

    void recycle(uint item)
    {
        free_item(item);
        --held;
    }

    bool crowded() const
        => _item_count > _items.length * 3 / 4;

    bool start_scan(ref const WifiScanConfig config)
    {
        if (!running || _scanning || _links[station].vif == none)
            return false;
        auto request = cast(ScanRequest*)ke_msg_alloc(scan_request, TASK_SCAN, task_host, ScanRequest.sizeof);
        *request = ScanRequest.init;
        foreach (ubyte number; 1 .. 14)
        {
            if (config.channel && number != config.channel)
                continue;
            const limit = _settings.region.limit(number);
            if (limit.dbm)
                request.channels[request.channel_count++] = ScanRequest.Channel(frequency(number), 0, config.passive || limit.quiet, limit.dbm);
        }
        if (!request.channel_count)
        {
            ke_msg_free(cast(ubyte*)request - message_header);
            return false;
        }
        if (config.ssid.length <= request.name.length)
        {
            request.name_length = cast(ubyte)config.ssid.length;
            request.name[0 .. config.ssid.length] = cast(const(ubyte)[])config.ssid;
        }
        request.name_count = 1;
        request.vif = _links[station].vif;
        request.source = _links[station].mac;
        request.duration = (config.dwell_ms ? config.dwell_ms : 110) * 1000;
        // The library fills in the channel number.
        static immutable ubyte[19] elements = [1, 8, 0x82, 0x84, 0x8b, 0x96, 12, 18, 24, 36, 50, 4, 48, 72, 96, 108, 3, 1, 0];
        scan_probe_req_ie[scan_elements .. scan_elements + elements.length] = elements;
        request.elements_length = elements.length;
        _scanning = true;
        _scan_ended = _scan_failed = false;
        ke_msg_send(request);
        wake();
        return true;
    }

    void stop_scan()
    {
        // The library looks at this when it is done with the current channel.
        if (_scanning)
            scan_env[scan_cancelled] = 1;
    }

private:
    RadioSettings _settings;
    RadioEvents _events;
    Link[link_count] _links;
    Peer[peers] _peers;
    MonoTime _deadline;
    bool _open, _closing, _messages, _idle = true;
    bool _scanning, _scan_ended, _scan_failed;

    Step[48] _steps;
    uint _step_first, _step_count;
    ushort _awaited;
    ubyte _adding = none;
    ubyte _announcer = none;    // the access point whose beacon the library sends
    bool _shared;

    Frame[transmit_slots] _frames;
    Given[TXDESC_CNT0] _given;
    ubyte _free = none, _first = none, _last = none, _done = none, _done_last = none;
    uint _pending;

    Item*[receive_items] _items;
    ubyte[receive_items] _arrived;
    uint _arrived_first, _arrived_count, _item_count;

    void clear()
    {
        foreach (ref frame; _frames)
            if (frame.data)
                free(frame.data);
        foreach (i; 0 .. _items.length)
            if (_items[i])
                free_item(i);
        foreach (ubyte i, ref frame; _frames)
        {
            frame = Frame.init;
            frame.next = i + 1 == _frames.length ? none : cast(ubyte)(i + 1);
        }
        _free = 0;
        _first = _last = _done = _done_last = none;
        _pending = 0;
        _links[] = Link.init;
        _peers[] = Peer.init;
        _step_first = _step_count = 0;
        _arrived_first = _arrived_count = 0;
        held = 0;
        _awaited = 0;
        _adding = _announcer = none;
        _shared = false;
        _closing = _messages = _scanning = _scan_ended = _scan_failed = false;
        _idle = true;
    }

    void close()
    {
        running = _open = false;
        library_release(LibraryUser.wifi);
        clear();
    }

    void fail(string reason)
    {
        error = reason;
        stop();
    }

    void wake()
    {
        _messages = true;
        wifi_signal_ready();
    }

    // ---- steps: each request to the library's MM task waits for the one before to be confirmed ----

    void push(Step step)
    {
        if (_step_count == _steps.length)
            return fail("Too many requests");
        _steps[(_step_first + _step_count++) % $] = step;
        wifi_signal_ready();
    }

    void push_network(ubyte link)
    {
        push(Step(Do.set_bssid, link));
        push(Step(Do.set_basic_rates, link));
        push(Step(Do.set_interval, link));
    }

    bool run_steps()
    {
        bool moved;
        while (_step_count && !_awaited)
        {
            const step = _steps[_step_first];
            if (step.what == Do.close && _scanning)
                break;
            _step_first = (_step_first + 1) % _steps.length;
            --_step_count;
            moved = true;
            run(step);
            if (!_open)
                break;
        }
        return moved;
    }

    void ask(T)(Mm id, auto ref const T request)
    {
        T* message = cast(T*)ke_msg_alloc(id, TASK_MM, task_host, T.sizeof);
        *message = request;
        ke_msg_send(message);
        _messages = true;
        _awaited = cast(ushort)(id + 1);
    }

    void run(ref const Step step)
    {
        Link* l = &_links[step.link];
        final switch (step.what)
        {
            case Do.add_interface:
                static struct Add
                {
                    ubyte type;
                    ubyte[6] mac;
                    bool p2p;
                }
                if (share_interface(*l))
                    break;
                _adding = step.link;
                ask(Mm.add_interface, Add(l.kind == LinkKind.access_point ? vif_type_ap : vif_type_sta, l.mac));
                break;

            case Do.remove_interface:
                if (l.vif == none)
                    break;
                const vif = l.vif;
                foreach (ref o; _links)
                    if (o.vif == vif)
                        o.vif = none;
                ask(Mm.remove_interface, vif);
                break;

            case Do.join_channel:
                l.joined = join_channel(*l);
                break;

            case Do.leave_channel:
                if (!l.joined)
                    break;
                l.joined = false;
                drop_frames((ref const Frame frame) => frame.link == step.link);
                const vif = _links[carrier_of(step.link)].vif;
                foreach (ubyte other, ref const o; _links)
                    if (o.joined && _links[carrier_of(other)].vif == vif)
                        return;
                chan_ctxt_unlink(vif);
                break;

            case Do.idle:
                bool idle = true;
                foreach (ref const o; _links)
                    idle &= !o.joined;
                if (idle == _idle)
                    break;
                _idle = idle;
                ask(Mm.set_idle, idle);
                break;

            case Do.set_bssid:
                static struct Bssid
                {
                    ubyte[6] mac;
                    ubyte vif;
                }
                if (l.vif != none)
                    ask(Mm.set_bssid, Bssid(l.kind == LinkKind.access_point ? l.mac : l.bssid, l.vif));
                break;

            case Do.set_basic_rates:
                static struct BasicRates
                {
                    uint rates;
                    ubyte vif;
                    ubyte band;
                }
                if (l.vif != none)
                    ask(Mm.set_basic_rates, BasicRates(0x0F, l.vif));
                break;

            case Do.set_interval:
                static struct Interval
                {
                    ushort interval;
                    ubyte vif;
                }
                // For a station the library keeps this with its access point, so that has to be there.
                if (l.vif != none && (l.kind == LinkKind.access_point || l.ap != none))
                    ask(Mm.set_beacon_interval, Interval(l.interval, l.vif));
                break;

            case Do.change_beacon:
                if (_announcer == none || _announcer == step.link)
                    send_beacon(*l);
                break;

            case Do.activate:
            case Do.deactivate:
                static struct State
                {
                    ushort id;
                    bool active;
                    ubyte vif;
                }
                const active = step.what == Do.activate;
                if (l.vif == none || l.active == active || (active && l.kind == LinkKind.station && l.ap == none))
                    break;
                l.active = active;
                if (l.kind == LinkKind.access_point && !change_announcer(step.link))
                    break;
                ask(Mm.set_vif_state, State(l.id, active, l.vif));
                break;

            case Do.add_peer:
                const number = add_station(step);
                if (l.kind == LinkKind.station && number != none)
                {
                    l.ap = number;
                    l.bssid = step.mac;
                    push_network(step.link);
                    push(Step(Do.peer_added, step.link, step.mac));
                }
                else if (!_closing)
                    _events.peer_added(step.link, step.mac, number == none ? 0 : number, number != none);
                break;

            case Do.peer_added:
                if (!_closing && l.ap != none)
                    _events.peer_added(step.link, step.mac, l.ap, true);
                break;

            case Do.remove_peer:
                const number = find_peer(step.link, step.mac);
                if (number == none)
                    break;
                drop_frames((ref const Frame frame) => frame.to == number);
                if (_peers[number].announced)
                    announce(step.link, _peers[number].id, false);
                _peers[number] = Peer.init;
                if (l.ap == number)
                    l.ap = none;
                mm_sta_del(number);
                _messages = true;
                if (!_closing)
                    _events.peer_removed(number);
                break;

            case Do.link_started:
                if (!_closing)
                    _events.link_started(step.link, l.joined);
                break;

            case Do.link_stopped:
                if (!_closing)
                    _events.link_stopped(step.link);
                break;

            case Do.close:
                close();
                break;
        }
    }

    // A monitor listens through the station's interface.
    ubyte carrier_of(ubyte link) const
        => _links[link].kind == LinkKind.monitor ? station : link;

    bool join_channel(ref Link l)
    {
        const carrier = &_links[l.kind == LinkKind.monitor ? station : cast(ubyte)(&l - _links.ptr)];
        if (carrier.vif == none)
            return false;
        VifInfo* vif = &vif_info_tab[carrier.vif];
        if (!vif.channel)
        {
            const centre = frequency(l.number);
            const request = ChannelRequest(0, 0, centre, centre, 0, allowed_power(l));
            ubyte index;
            if (chan_ctxt_add(&request, &index) != 0)
                return false;
            chan_ctxt_link(carrier.vif, index);
            foreach (i, ref value; vif.edca)
                value = (cast(const(uint)*)cast(size_t)edca_registers)[i];
            vif.flags = 0;
            vif.sleeping = 0;
        }
        apply_power(l);
        return true;
    }

    byte allowed_power(ref const Link l) const
        => cast(byte)(_settings.power && _settings.power < l.limit ? _settings.power : l.limit);

    void apply_power(ref const Link l)
    {
        byte power = allowed_power(l);
        ubyte index;
        tpc_update_vif_tx_power(&vif_info_tab[_links[carrier_of(cast(ubyte)(&l - _links.ptr))].vif], &power, &index);
    }

    bool share_interface(ref Link l)
    {
        if (l.kind != LinkKind.access_point)
            return false;
        foreach (ref const o; _links[first_ap .. $])
        {
            if (o.vif == none)
                continue;
            l.vif = o.vif;
            _shared = true;
            volatileStore(cast(uint*)cast(size_t)address_mask, own_address_bits);
            return true;
        }
        return false;
    }

    // Returns whether the library has to start or stop its beacon. It goes on with that of another access point when one stops.
    bool change_announcer(ubyte link)
    {
        if (_links[link].active)
        {
            if (_announcer != none)
                return false;
            _announcer = link;
            prepare_group(_links[link]);
            return true;
        }
        if (_announcer != link)
            return false;
        foreach (ref peer; _peers)
            if (peer.used && peer.link == link && peer.announced)
                announce(link, peer.id, peer.announced = false);
        if (_links[link].announced)
            announce(link, 0, _links[link].announced = false);
        _announcer = none;
        foreach (ubyte other; first_ap .. link_count)
        {
            if (!_links[other].active)
                continue;
            _announcer = other;
            _links[other].announced = _links[other].beacon_due = false;
            foreach (ref peer; _peers)
                if (peer.link == other)
                    peer.announced = false;
            push(Step(Do.change_beacon, other));
            return false;
        }
        return true;
    }

    // Group frames go to a station entry of their own, whose address only has to look like a group address.
    void prepare_group(ref const Link l)
    {
        StaInfo* sta = &sta_info_tab[peers + l.vif];
        sta.mac = [1, 0, 0, 0, 0, 0];
        sta.index = cast(ubyte)(peers + l.vif);
        apm_env.vif = l.vif;
        apm_env.group_sta = sta.index;
    }

    void send_beacon(ref const Link l)
    {
        static struct Beacon
        {
            uint unused;
            ushort length;
            ushort tim;
            ubyte tim_length;
            ubyte vif;
            ubyte[2] unused2;
        }
        if (l.vif == none || !l.beacon_length)
            return;
        // The library sends its own copy of the map and only takes the DTIM period from ours.
        auto message = cast(Beacon*)ke_msg_alloc(Mm.change_beacon, TASK_MM, task_host, cast(ushort)(Beacon.sizeof + l.beacon_length));
        *message = Beacon(0, l.beacon_length, l.tim, 6, l.vif);
        (cast(ubyte*)(message + 1))[0 .. l.beacon_length] = l.beacon[0 .. l.beacon_length];
        ke_msg_send(message);
        _messages = true;
        _awaited = Mm.change_beacon + 1;
    }

    ubyte add_station(ref const Step step)
    {
        const l = &_links[step.link];
        if (l.vif == none || find_peer(step.link, step.mac) != none)
            return none;
        ClientRequest request;
        request.mac = step.mac;
        request.vif = l.vif;
        ubyte number, slot;
        if (mm_sta_add(&request, &number, &slot) != 0)
            return none;
        _messages = true;
        if (number >= peers)
        {
            mm_sta_del(number);
            return none;
        }
        _peers[number] = Peer.init;
        _peers[number].used = true;
        _peers[number].link = step.link;
        _peers[number].mac = step.mac;
        _peers[number].rates.start(null);
        sta_info_tab[number].policy.key = (number + 8) << 10;
        sta_info_tab[number].policy.control = 0x2200;
        return number;
    }

    ubyte find_peer(uint link, scope const(ubyte)[] mac) const
    {
        foreach (ubyte i, ref const peer; _peers)
            if (peer.used && peer.link == link && peer.mac == mac)
                return i;
        return none;
    }

    // What the library says to the host. This runs in its task.
    void message(ref const ipc_e2a_msg message)
    {
        const data = cast(const(ubyte)*)message.param.ptr;
        if (message.id == _awaited)
        {
            _awaited = 0;
            if (message.id == Mm.add_interface + 1 && _adding != none)
            {
                if (data[0] == 0)
                    _links[_adding].vif = data[1];
                _adding = none;
            }
            return;
        }
        switch (message.id)
        {
            case Mm.power_save:
                if (data[0] < peers)
                    _peers[data[0]].asleep = data[1] != 0;
                else
                    foreach (ref l; _links)
                        if (l.vif == data[0] - peers)
                            l.asleep = data[1] != 0;
                break;

            // A client asks for one of its frames. For the group this comes with every beacon.
            case Mm.traffic_wanted:
                if (data[0] < peers)
                    _peers[data[0]].polled = true;
                else
                    foreach (ubyte i, ref l; _links)
                    {
                        if (i == _announcer)
                            l.group_turn = cast(ubyte)waiting(i, everybody);
                        else if (l.kind == LinkKind.access_point && l.active)
                            l.beacon_due = true;
                    }
                wifi_signal_ready();
                break;

            case scan_request + 1:
                if (data[0])
                {
                    _scanning = false;
                    _scan_ended = _scan_failed = true;
                }
                break;

            case scan_request + 2:
                _scanning = false;
                _scan_ended = true;
                break;

            default:
                break;
        }
    }

    // ---- sending ----

    ubyte destination(uint link, scope const(ubyte)[] mac) const
    {
        if (_links[link].kind == LinkKind.station)
            return _links[link].ap == none ? nobody : _links[link].ap;
        if (mac[0] & 1)
            return everybody;
        const number = find_peer(link, mac);
        return number == none ? nobody : number;
    }

    bool is_asleep(uint link, ubyte to) const
        => to == everybody ? _links[link].asleep : to < peers && _peers[to].asleep;

    uint waiting(uint link, ubyte to) const
    {
        uint count;
        for (ubyte i = _first; i != none; i = _frames[i].next)
            count += _frames[i].link == link && _frames[i].to == to;
        return count;
    }

    void append(ref ubyte first, ref ubyte last, ubyte slot)
    {
        _frames[slot].next = none;
        if (first == none)
            first = slot;
        else
            _frames[last].next = slot;
        last = slot;
    }

    void finish(ubyte slot, bool arrived)
    {
        Frame* frame = &_frames[slot];
        frame.state = State.done;
        frame.arrived = arrived;
        append(_done, _done_last, slot);
        wifi_signal_ready();
    }

    // Takes frames that wait out of the queue, and returns how each one left it.
    void each_waiting(scope State delegate(ubyte slot, ref Frame frame) nothrow @nogc decide)
    {
        ubyte before = none;
        for (ubyte slot = _first; slot != none;)
        {
            Frame* frame = &_frames[slot];
            const next = frame.next;
            const state = decide(slot, *frame);
            if (state == State.waiting)
                before = slot;
            else
            {
                if (before == none)
                    _first = next;
                else
                    _frames[before].next = next;
                if (_last == slot)
                    _last = before;
                if (state == State.done && frame.state != State.done)
                    finish(slot, false);
            }
            slot = next;
        }
    }

    void drop_frames(scope bool delegate(ref const Frame frame) nothrow @nogc which)
    {
        each_waiting((ubyte, ref Frame frame) => which(frame) ? State.done : State.waiting);
    }

    void pump()
    {
        bool data_full = _holding, management_full = _holding;
        foreach (ubyte i, ref link; _links)
            if (link.beacon_due && link.active)
                link.beacon_due = !give_beacon(i);
        each_waiting((ubyte slot, ref Frame frame) {
            Link* link = &_links[frame.link];
            const vif = _links[carrier_of(frame.link)].vif;
            if (vif == none || !txl_cntrl_tx_check(&vif_info_tab[vif]))
                return State.waiting;
            if (frame.to == nobody)
            {
                if (management_full)
                    return State.waiting;
                const state = give_management(slot, frame, vif);
                management_full = state == State.waiting;
                return state;
            }
            const asleep = is_asleep(frame.link, frame.to);
            if (data_full || (asleep && !(frame.to == everybody ? link.group_turn != 0 : _peers[frame.to].polled)))
                return State.waiting;
            const more = asleep && waiting(frame.link, frame.to) > 1;
            if (!give_data(slot, frame, *link, more))
            {
                data_full = true;
                return State.waiting;
            }
            if (asleep && frame.to == everybody)
                --link.group_turn;
            else if (asleep)
                _peers[frame.to].polled = false;
            return State.given;
        });
        update_maps();
    }

    // The library has only a few of these buffers.
    State give_management(ubyte slot, ref Frame frame, ubyte vif)
    {
        TxDescriptor* descriptor = library_frame(frame.data, vif);
        if (!descriptor)
            return State.waiting;
        descriptor.sent = &management_sent;
        descriptor.sent_context = cast(void*)cast(size_t)slot;
        // The library calls back for this frame from now on, and may already do so in here.
        frame.state = State.given;
        return txl_frame_push(descriptor, 3) ? State.given : State.done;
    }

    // A clear-to-send frame to this radio's own address, which makes every station in range wait.
    void reserve_pause()
    {
        if (!_pause_wanted)
            return;
        if (pause_drain && pause_mode)
            foreach (ref slot; _tx_slots)
                if (slot.used)
                    return;
        const waited = (volatileLoad(cast(uint*)0x2c000040) - _pause_asked) / 64;
        ++pause_loop[waited < 15 ? waited : 15];
        ubyte vif = none;
        foreach (ref link; _links)
            if (link.active && link.vif != none && txl_cntrl_tx_check(&vif_info_tab[link.vif]))
                vif = link.vif;
        _pause_wanted = false;
        if (pause_mode < 2 || vif == none)
            return _paused();
        const ubyte[6] mac = _default_mac;
        const length = _pause_length;
        const ubyte[10] frame = [0xc4, 0, cast(ubyte)length, cast(ubyte)(length >> 8), mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]];
        if (!give_control(frame, vif, &pause_sent))
        {
            ++pause_counts[2];
            _paused();
        }
    }

    // Ends the reservation early, because a pause is usually shorter than the longest it may take.
    void release_reservation()
    {
        if (!_reserved || _holding)
            return;
        _reserved = false;
        ubyte vif = none;
        foreach (ref link; _links)
            if (link.active && link.vif != none && txl_cntrl_tx_check(&vif_info_tab[link.vif]))
                vif = link.vif;
        if (!release_air || vif == none)
            return;
        const ubyte[6] mac = _default_mac;
        const ubyte[16] frame = [0xe4, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]];
        released += give_control(frame, vif, &release_sent);
    }

    bool give_control(scope const(ubyte)[] frame, ubyte vif, typeof(TxDescriptor.sent) sent)
    {
        TxDescriptor* descriptor = library_frame(frame, vif);
        if (!descriptor)
            return false;
        descriptor.sent = sent;
        descriptor.sent_context = descriptor.hardware;
        // txl_frame_push would wait for an acknowledgement.
        descriptor.hardware.next_frame = descriptor.hardware.next_part = 0;
        descriptor.hardware.acknowledge = 0;
        descriptor.hardware.control = pause_control;
        descriptor.hardware.status = 0;
        return txl_cntrl_push_int(descriptor, cast(ubyte)pause_queue);
    }

    TxDescriptor* library_frame(scope const(ubyte)[] data, ubyte vif)
    {
        TxDescriptor* descriptor = txl_frame_get(management_max);
        if (!descriptor)
            return null;
        (descriptor.buffer + tx_buffer_frame)[0 .. data.length] = data[];
        descriptor.hardware.end = descriptor.hardware.start + cast(uint)data.length - 1;
        descriptor.hardware.length = cast(uint)data.length + 4;
        descriptor.header_length = 0;
        descriptor.trailer_length = 0;
        descriptor.host.vif_idx = vif;
        descriptor.host.staid = no_station;
        return descriptor;
    }

    // The library has only one beacon, so those of the other access points go out as frames right after it.
    bool give_beacon(ubyte link)
    {
        const l = &_links[link];
        if (!l.beacon_length || l.beacon_length > management_max || !txl_cntrl_tx_check(&vif_info_tab[l.vif]))
            return true;
        TxDescriptor* descriptor = library_frame(l.beacon[0 .. l.beacon_length], l.vif);
        if (!descriptor)
            return false;
        // The map has one byte, enough for every client there can be.
        ubyte* map = descriptor.buffer + tx_buffer_frame + l.tim;
        map[4] = l.announced;
        map[5] = 0;
        foreach (ref const peer; _peers)
            if (peer.used && peer.link == link && peer.announced)
                map[5] |= 1 << (peer.id & 7);
        descriptor.sent = &beacon_sent;
        descriptor.sent_context = cast(void*)cast(size_t)link;
        txl_frame_push(descriptor, 3);
        return true;
    }

    // Fails only while the library has no room.
    bool give_data(ubyte slot, ref Frame frame, ref Link link, bool more)
    {
        size_t which;
        while (which < _tx_slots.length && _tx_slots[which].used)
            ++which;
        if (which == _tx_slots.length)
            return false;
        txdesc_host* descriptor = ipc_host_txdesc_get(_bl_hw.ipc_env);
        if (!descriptor)
            return false;

        const group = frame.to == everybody;
        Peer* peer = group ? null : &_peers[frame.to];
        const secured = !frame.plain && (group ? link.group_keyed : peer.keyed);
        Given* given = &_given[which];
        frame.state = State.given;
        given.frame = slot;
        given.vif = link.vif;
        given.sta = group ? cast(ubyte)(peers + link.vif) : frame.to;
        given.secured = secured;

        ubyte[longest_data_header] header;
        size_t length;
        const(ubyte)[] payload;
        ubyte[snap_length] snap;
        size_t snap_size;
        if (frame.type == Encapsulation.native)
        {
            length = data_header_length(frame.data);
            header[0 .. length] = frame.data[0 .. length];
            payload = frame.data[length .. $];
            if (!(header[0] & 0x80) && !group && peer.wmm && frame.tid != no_tid)
            {
                header[0] |= 0x80;
                header[length++] = frame.tid;
                header[length++] = 0;
            }
        }
        else
        {
            const path = link.kind == LinkKind.station ? Path.to_ap : Path.from_ap;
            length = put_data_header(header, path, frame.data, link.mac, link.bssid, secured, !group && peer.wmm && frame.tid != no_tid ? frame.tid : -1);
            snap_size = put_snap(snap, frame.data);
            payload = frame.data[14 .. $];
        }
        header[1] = cast(ubyte)((header[1] & ~0x60) | (secured ? 0x40 : 0) | (more ? 0x20 : 0));

        given.header[0 .. length] = header[0 .. length];
        if (secured)
        {
            const number = group ? ++link.group_number : ++peer.packet_number;
            const index = group ? link.group_index : 0;
            const ubyte[8] encryption = [cast(ubyte)number, cast(ubyte)(number >> 8), 0, cast(ubyte)(0x20 | index << 6),
                cast(ubyte)(number >> 16), cast(ubyte)(number >> 24), cast(ubyte)(number >> 32), cast(ubyte)(number >> 40)];
            given.header[length .. length + 8] = encryption;
            length += 8;
        }
        given.header[length .. length + snap_size] = snap[0 .. snap_size];
        given.header_length = cast(ubyte)(length + snap_size);

        given.policy = *sta_info_tab[given.sta].policy;
        given.policy.key = (given.policy.key & 0xFFC00) | (!secured ? 0 : group ? link.group_slot : frame.to + 8);
        if (group)
            given.policy.rates = tx_rate(22, 1);
        else
        {
            given.rates = peer.rates.retries;
            foreach (i, rate; given.rates)
                given.policy.rates[i] = tx_rate(rate, RateChoice.tries_each, peer.short_guard);
        }
        foreach (i, rate; given.policy.rates)
            given.policy.power[i] = tpc_get_vif_tx_power_vs_rate(rate);

        (cast(ubyte*)descriptor.eth_packet.ptr)[0 .. payload.length] = payload;

        tx_slot* host = &_tx_slots[which];
        host.used = true;
        host.pb = pbuf.init;
        host.pb.payload = &host.hdr;
        host.pb.tot_len = host.pb.len = cast(ushort)payload.length;
        host.pb.ref_ = 1;
        host.hdr = bl_txhdr.init;
        host.hdr.p = cast(uint*)&host.pb;
        host.hdr.host.pbuf_addr = cast(uint)cast(size_t)&host.pb;
        host.hdr.host.packet_addr = 0x1111_1111;    // anything but zero
        host.hdr.host.packet_len = cast(ushort)payload.length;
        host.hdr.host.status_addr = cast(uint)cast(size_t)&host.hdr.status;
        host.hdr.host.pbuf_chained_ptr[0] = cast(uint)cast(size_t)descriptor.eth_packet.ptr;
        host.hdr.host.pbuf_chained_len[0] = cast(uint)payload.length;
        descriptor.ready = 0;
        descriptor.host = host.hdr.host;
        ipc_host_txdesc_push(_bl_hw.ipc_env, &host.pb);
        return true;
    }

    void data_sent(size_t which)
    {
        enum uint arrived = 1 << 23;
        tx_slot* host = &_tx_slots[which];
        Given* given = &_given[which];
        const status = host.hdr.status;
        host.used = false;
        if (_frames[given.frame].state != State.given)
            return;
        if (given.sta < peers && _peers[given.sta].used && (status & never_sent) == went_out)
            _peers[given.sta].rates.sent(given.rates, (status & arrived) != 0, (status >> 8 & 0xFF) + 1);
        finish(given.frame, (status & arrived) != 0);
    }

    void report_sent()
    {
        // Only what is done by now, because each report can add another.
        ubyte slot = _done;
        _done = _done_last = none;
        while (slot != none)
        {
            Frame* frame = &_frames[slot];
            const next = frame.next, arrived = frame.arrived, own = frame.own;
            free(frame.data);
            *frame = Frame.init;
            frame.next = _free;
            _free = slot;
            --_pending;
            if (!own)
                _events.sent(slot, arrived);
            slot = next;
        }
    }

    void update_maps()
    {
        foreach (ubyte i, ref peer; _peers)
        {
            if (!peer.used || _links[peer.link].kind != LinkKind.access_point)
                continue;
            const wanted = peer.asleep && waiting(peer.link, i) != 0;
            if (wanted == peer.announced)
                continue;
            peer.announced = wanted;
            announce(peer.link, peer.id, wanted);
        }
        foreach (ubyte i, ref link; _links)
        {
            const wanted = link.active && link.asleep && waiting(i, everybody) != 0;
            if (link.kind != LinkKind.access_point || wanted == link.announced)
                continue;
            link.announced = wanted;
            announce(i, 0, wanted);
        }
    }

    void announce(ubyte link, ushort id, bool wanted)
    {
        if (link != _announcer)
            return;
        static struct Map
        {
            ushort id;
            bool wanted;
            ubyte vif;
        }
        auto message = cast(Map*)ke_msg_alloc(Mm.update_map, TASK_MM, task_host, Map.sizeof);
        *message = Map(id, wanted, _links[link].vif);
        ke_msg_send(message);
        wake();
    }

    // ---- receiving ----

    // This runs in the library's task.
    void receive(ref const rx_header header)
    {
        if (!running || header.length < management_header)
            return;
        if (_links[monitor].raised)
            take(header, true);

        const frame = header.payload.start;
        const first = header.payload.last + 1 - frame;
        const kind = frame[0] & 0x0C;
        if (first < management_header || (kind != 0 && kind != 8))
            return;
        // The filter lets everything in for a monitor.
        const group = (frame[4] & 1) != 0;
        bool ours = group;
        foreach (ref const link; _links)
            ours |= link.kind != LinkKind.monitor && link.joined && frame[4 .. 10] == link.mac;
        if (!ours)
            return;
        if (kind == 8 && header.length > 1000)
        {
            const rate = header.rate[0] >> 12 & 0xf;
            foreach (ref s; seen)
            {
                if (s.count && (s.rate != rate || s.more != header.rate[1]))
                    continue;
                s.rate = rate;
                s.more = header.rate[1];
                ++s.count;
                s.retries += frame[1] >> 3 & 1;
                break;
            }
        }
        if (kind == 8)
        {
            // Nothing in it, or in pieces.
            if (frame[0] & 0x40 || frame[1] & 0x04 || frame[22] & 0x0F)
                return;
            if (group && !(header.status & rx_status_known_sender))
                return;
            if (frame[1] & 0x40 && (header.status & decryption) != decrypted_ccmp)
                return;
        }
        take(header, false);
    }

    void take(ref const rx_header header, bool raw)
    {
        size_t slot;
        while (slot < _items.length && _items[slot])
            ++slot;
        if (slot == _items.length)
            return;
        auto item = cast(Item*)alloc(Item.sizeof + header.length, Item.alignof).ptr;
        if (!item)
            return;
        *item = Item.init;
        item.length = header.length;
        size_t copied;
        for (const(rx_payload)* part = header.payload; part && copied < header.length; part = part.next)
        {
            size_t n = part.last + 1 - part.start;
            if (n > header.length - copied)
                n = header.length - copied;
            item.data[copied .. copied + n] = part.start[0 .. n];
            copied += n;
        }
        item.rssi = header.rssi;
        item.info.raw = raw;
        const above = header.rssi - noise_floor;
        item.info.rssi = above < 0 ? 0 : cast(ubyte)above;
        item.management = !raw && (item.data[0] & 0x0C) == 0;
        if (copied != header.length || (!raw && !item.management && !describe_data(*item, header.status)))
        {
            free(item.memory);
            return;
        }
        if (item.management)
        {
            phy_channel_info channel;
            phy_get_channel(&channel, 0);
            item.channel = channel_number(channel.info1 >> 16);
        }
        _items[slot] = item;
        ++_item_count;
        _arrived[(_arrived_first + _arrived_count++) % $] = cast(ubyte)slot;
        wifi_signal_ready();
    }

    static bool describe_data(ref Item item, uint status)
    {
        enum ubyte ccmp = 6, unencrypted = 7;
        const data = item.data;
        size_t length = data_header_length(data);
        if (!length)
            return false;
        const qos = (data[0] & 0x80) != 0, four = (data[1] & 3) == 3;
        const at = four ? 30 : 24;
        item.bundle = qos && (data[at] & 0x80) != 0;
        Received* info = &item.info;
        const sender = (status >> 15 & 0x3FF) - 8;
        info.stranger = !(status & rx_status_known_sender) || sender >= peers;
        info.peer = info.stranger ? 0 : cast(ushort)sender;
        info.sequence = (data[22] | data[23] << 8) >> 4;
        info.tid = qos ? data[at] & 7 : no_tid;
        info.retry = (data[1] & 0x08) != 0;
        info.group = (data[4] & 1) != 0;
        info.encryption = unencrypted;
        if (data[1] & 0x40)
        {
            if (data.length <= length + 8)
                return false;
            const e = data[length .. length + 8];
            info.packet_number = e[0] | e[1] << 8 | ulong(e[4] | e[5] << 8 | e[6] << 16 | uint(e[7]) << 24) << 16;
            info.encryption = ccmp;
            length += 8;
        }
        item.payload = cast(ubyte)length;
        return true;
    }

    void deliver()
    {
        foreach (_; 0 .. 16)
        {
            if (!_arrived_count || !running)
                break;
            const slot = _arrived[_arrived_first];
            _arrived_first = (_arrived_first + 1) % _arrived.length;
            --_arrived_count;
            Item* item = _items[slot];
            if (item.management)
            {
                if (!block_ack(item.data))
                    _events.management(item.data, item.rssi, item.channel);
                free_item(slot);
                continue;
            }
            ++held;
            if (!_events.received(item.info, slot))
                recycle(slot);
        }
    }

    // A peer asks before it bundles the frames of one traffic class, and says when it no longer does.
    bool block_ack(scope const(ubyte)[] frame)
    {
        enum ubyte action = 0xD0, category = 3, request = 0, response = 1, end = 2;
        enum uint clear_block_acks = 0x80;
        if (frame[0] != action || frame.length < management_header + 6 || frame[management_header] != category)
            return false;
        const body = frame[management_header .. $];
        foreach (ubyte link, ref const l; _links)
        {
            const number = l.kind == LinkKind.monitor || frame[4 .. 10] != l.mac ? none : find_peer(link, frame[10 .. 16]);
            if (number == none)
                continue;
            if (body[1] == end)
            {
                // The top bits are the class, and the one below says that the sender of the frames ends it.
                if (body[3] & 0x08)
                    _events.session(number, body[3] >> 4, 0);
                return true;
            }
            if (body[1] != request || body.length < 9)
                return true;
            const wanted = (body[3] | body[4] << 8) >> 6;
            const size = !wanted || wanted > window_max ? window_max : wanted;
            const tid = body[3] >> 2 & 15;
            const ushort agreed = cast(ushort)(size << 6 | tid << 2 | 2);
            ubyte[management_header + 9] answer;
            answer[0] = action;
            answer[4 .. 10] = frame[10 .. 16];
            answer[10 .. 16] = l.mac;
            answer[16 .. 22] = frame[16 .. 22];
            const ubyte[9] accept = [category, response, body[2], 0, 0, cast(ubyte)agreed, cast(ubyte)(agreed >> 8), 0, 0];
            answer[management_header .. $] = accept;
            const slot = transmit(link, answer, Encapsulation.management, true, no_tid);
            if (slot < 0)
                return true;
            _frames[slot].own = true;
            // As the library does, so that the hardware forgets what it got before.
            uint* control = cast(uint*)cast(size_t)receive_control;
            volatileStore(control, volatileLoad(control) | clear_block_acks);
            _events.session(number, tid, size);
            return true;
        }
        return true;
    }

    void free_item(size_t slot)
    {
        free(_items[slot].memory);
        _items[slot] = null;
        --_item_count;
    }
}


package:

// Called by wifi.d for what the library tells the host.
bool radio_message(ref const ipc_e2a_msg message)
{
    if (!_radio._open)
        return false;
    _radio.message(message);
    return true;
}

void radio_sent(void* host_id)
{
    foreach (i, ref slot; _tx_slots)
        if (&slot.pb == host_id && slot.used)
            return _radio.data_sent(i);
}


// Symbols the low-level files read or call
public extern(C):

__gshared ubyte[52] sm_env;
__gshared ApTable apm_env;
__gshared const(wpa_funcs)* wpa_cbs = &no_supplicant;
__gshared const(void)* wps_cbs;
__gshared ReceiveEnv rxu_cntrl_env;
__gshared uint mac_payload_offset;

__gshared ubyte[4] scanu_state;
__gshared ubyte[4] me_state;
__gshared ubyte[4] sm_state;
__gshared ubyte[4] apm_state;
__gshared ubyte[4] bam_state;
__gshared ubyte[4] cfg_state;

immutable HandlerTable[2] scanu_state_handler;
immutable HandlerTable scanu_default_handler;
immutable HandlerTable me_default_handler = HandlerTable(&_config_handlers[0], _config_handlers.length);
immutable HandlerTable sm_default_handler = HandlerTable(&_station_handlers[0], _station_handlers.length);
immutable HandlerTable apm_default_handler;
immutable HandlerTable bam_default_handler;
immutable HandlerTable cfg_default_handler;

void me_init()
{
    sm_env[] = 0;
    apm_env = ApTable.init;
}

void rxu_cntrl_init()
{
    co_list_init(&rxu_cntrl_env.upload);
}

// Received frames are copied at once, so these two events have nothing to do.
void rxu_cntrl_evt(int)
{
    ke_evt_clear(1 << 20);
}

void rxu_swdesc_upload_evt(int)
{
    ke_evt_clear(1 << 29);
}

// Returning 0 has the library release the frame.
int rxu_cntrl_frame_handle(rx_descriptor* descriptor)
{
    if (descriptor.header.status & rx_status_success)
        _radio.receive(*descriptor.header);
    return 0;
}

bool txu_cntrl_push(TxDescriptor* frame, uint queue)
{
    const which = (frame.host.pbuf_addr - cast(uint)cast(size_t)_tx_slots.ptr) / tx_slot.sizeof;
    Given* given = &_radio._given[which];
    // The library looked these up by address, which does not work for a station or a four-address frame.
    frame.host.vif_idx = given.vif;
    frame.host.staid = given.sta;
    frame.host.tid = 0xFF;
    if (!txl_cntrl_tx_check(&vif_info_tab[given.vif]))
    {
        txl_cntrl_inc_pck_cnt();
        bool enabled = irq_disable();
        txl_cfm_push(frame, never_sent, queue);
        if (enabled)
            irq_enable();
        return false;
    }
    frame.policy = &given.policy;
    frame.length = frame.host.packet_len;
    frame.llc_length = 0;
    frame.header_length = given.header_length;
    frame.trailer_length = given.secured ? 8 : 0;
    return txl_cntrl_push(frame, queue);
}

// The header goes right before the end.
void txu_cntrl_frame_build(TxDescriptor* frame, ubyte* end)
{
    const which = (frame.host.pbuf_addr - cast(uint)cast(size_t)_tx_slots.ptr) / tx_slot.sizeof;
    const given = &_radio._given[which];
    (end - given.header_length)[0 .. given.header_length] = given.header[0 .. given.header_length];
}

void txu_cntrl_cfm(TxDescriptor* frame)
{
    TxConfirm* confirm = frame.hardware.confirm;
    confirm.status |= 1;
    confirm.done = 0x101;
    txdesc_host* slot = cast(txdesc_host*)(cast(ubyte*)frame - txdesc_host.pad_txdesc.offsetof);
    slot.ready = 0;
    *cast(uint*)cast(size_t)frame.host.status_addr = confirm.status;
}

const(ubyte)* mac_ie_find(const(ubyte)* elements, ushort length, ubyte id)
{
    const(ubyte)* end = elements + length;
    while (end - elements >= 2 && end - elements >= 2 + elements[1])
    {
        if (elements[0] == id)
            return elements;
        elements += 2 + elements[1];
    }
    return null;
}

// Frames for sleeping clients wait in the radio, so the library never holds any.
bool apm_tx_int_ps_check(TxDescriptor*)
    => true;

void apm_tx_int_ps_postpone(TxDescriptor*, StaInfo*)
{
}

TxDescriptor* apm_tx_int_ps_get_postpone(VifInfo*, StaInfo*, int* stop)
{
    *stop = 0;
    return null;
}

void apm_tx_int_ps_clear(VifInfo*, ubyte)
{
}

void me_beacon_check(ubyte, ushort, uint)
{
}

void me_tx_cfm_singleton(TxDescriptor*)
{
}

void txu_cntrl_tkip_mic_append(TxDescriptor*, ubyte)
{
}

void sm_set_channel_coex_connected()
{
}

bool replay_counter_validate(void*, uint, uint)
    => true;

int cfg_api_element_general_get(void*, void*, void*)
    => 0;

int cfg_api_element_general_set(void*, void*, void*)
    => 0;

// Adding or removing a station's interface calls these.
private immutable wpa_funcs no_supplicant = {
    wpa_sta_init: &nothing_to_do,
    wpa_sta_deinit: &nothing_to_do,
    wpa_sta_connect: &nothing_to_connect,
};

private bool nothing_to_do()
    => true;

private void nothing_to_connect(void*)
{
}


extern(D):
private:

enum ubyte station = 0, monitor = 1, first_ap = 2;
enum size_t link_count = WifiRadio.access_points + 2;

// Where a frame goes, besides to a peer. Management frames have their receiver in them.
enum ubyte none = 0xFF, nobody = 0xFF, everybody = 0xFE;
enum ubyte no_station = 0xFF;

// The top two bits of a frame's status. The hardware sets only the first when it's done, whether the frame arrived or not.
enum uint never_sent = 0xC000_0000, went_out = 0x8000_0000;
enum uint decryption = 7 << 2, decrypted_ccmp = 7 << 2;
enum size_t payload_max = 1600;
enum size_t management_max = 256;
enum uint sleeping_max = 16;
enum ubyte vif_type_sta = 0, vif_type_ap = 2;
enum uint edca_registers = 0x24B0_0200;
enum uint receive_control = 0x24B0_0054;
enum uint address_mask = 0x24B0_001C;
enum uint own_address_bits = 0x300;     // the lowest two of the last byte
static assert(WifiRadio.access_points <= 2 && WifiRadio.clients < 8);

// Frames in one bundle, as many as the library's own code agrees to.
enum uint window_max = 12;
enum size_t tx_buffer_frame = 348;
enum size_t message_header = 12;
enum size_t scan_elements = 36, scan_cancelled = 10;
enum ubyte task_host = 9;

enum Mm : ushort
{
    add_interface = 6,
    remove_interface = 8,
    set_beacon_interval = 16,
    set_basic_rates = 18,
    set_bssid = 20,
    set_vif_state = 24,
    set_idle = 26,
    change_beacon = 45,
    update_map = 47,
    connection_lost = 49,
    power_save = 55,
    traffic_wanted = 56,
}

enum : ushort
{
    scan_request = TASK_SCAN << 10,
    config_request = TASK_ME << 10,
    channel_config_request = (TASK_ME << 10) + 2,
}

enum Do : ubyte
{
    add_interface,
    remove_interface,
    join_channel,
    leave_channel,
    idle,
    set_bssid,
    set_basic_rates,
    set_interval,
    change_beacon,
    activate,
    deactivate,
    add_peer,
    peer_added,
    remove_peer,
    link_started,
    link_stopped,
    close,
}

struct Step
{
    Do what;
    ubyte link;
    ubyte[6] mac;
}

struct Link
{
    LinkKind kind;
    ubyte vif = none;
    ubyte number;
    byte limit;                 // dBm
    bool joined, active, raised;
    bool asleep, announced;     // a client sleeps, so group frames wait for the next beacon
    bool group_keyed, beacons_lost, beacon_due;
    ubyte group_turn;           // group frames that may follow the last beacon
    ubyte group_slot, group_index;
    ubyte ap = none;            // the peer a station joins
    ushort id, interval;
    ubyte[6] mac, bssid;
    ulong group_number;
    ushort beacon_length, tim;
    ubyte[512] beacon;
}

struct Peer
{
    bool used, keyed;
    bool wmm, short_guard;
    bool asleep, polled, announced;
    ubyte link;
    ushort id;
    ubyte[6] mac;
    ulong packet_number;
    RateChoice rates;
}

enum State : ubyte
{
    free,
    waiting,
    given,
    done,
}

struct Frame
{
    ubyte[] data;
    ubyte next = none;
    ubyte link, to;
    Encapsulation type;
    State state;
    bool plain, arrived;
    ubyte tid;
    bool own;       // sent by the radio itself
}

// What the library's task needs to send a frame it was given.
struct Given
{
    TxPolicy policy;
    ubyte[RateChoice.chain] rates;
    ubyte frame, vif, sta;
    bool secured;
    ubyte header_length;
    ubyte[longest_data_header + 8 + snap_length] header;
}

struct Item
{
nothrow @nogc:
    Received info;
    ushort length;
    bool management, bundle;
    byte rssi;
    ubyte channel, payload;

    inout(ubyte)[] data() inout return
        => (cast(inout(ubyte)*)(&this + 1))[0 .. length];
    void[] memory() return
        => (cast(void*)&this)[0 .. Item.sizeof + length];
}

alias Handler = extern(C) int function(ushort id, void* message, ubyte to, ubyte from) nothrow @nogc;

struct HandlerEntry
{
    uint id;
    Handler handler;
}

struct HandlerTable
{
    immutable(HandlerEntry)* entries;
    uint count;
}

struct ListHead
{
    void* first;
    void* last;
}

struct ReceiveEnv
{
    ubyte[64] unused;
    ListHead upload;
    ubyte[24] unused2;
}
static assert(ReceiveEnv.sizeof == 96);

struct ApTable
{
    ubyte[89] unused;
    ubyte vif;
    ubyte group_sta;
    ubyte[85] unused2;
}
static assert(ApTable.vif.offsetof == 89 && ApTable.sizeof == 176);

struct VifInfo
{
    ubyte[8] unused;
    uint[4] edca;
    ubyte[40] unused2;
    void* channel;
    ubyte[12] unused3;
    ubyte[6] mac;
    ubyte type;
    ubyte index;
    bool active;
    ubyte[241] unused4;
    ubyte sleeping;
    ubyte[1157] unused5;
    uint flags;
    ubyte[12] unused6;
}
static assert(VifInfo.channel.offsetof == 64 && VifInfo.mac.offsetof == 80 && VifInfo.sleeping.offsetof == 330);
static assert(VifInfo.flags.offsetof == 1488 && VifInfo.sizeof == 1504);

struct StaInfo
{
    ubyte[4] unused;
    ubyte[6] mac;
    ubyte[26] unused2;
    ushort aid;
    ubyte[2] unused3;
    ubyte index;
    ubyte[279] unused4;
    TxPolicy* policy;
    ubyte[44] unused5;
}
static assert(StaInfo.aid.offsetof == 36 && StaInfo.index.offsetof == 40 && StaInfo.policy.offsetof == 320 && StaInfo.sizeof == 368);

struct TxPolicy
{
    uint[3] unused;
    uint key;
    uint retries;
    uint[4] rates;
    uint[4] power;
    uint control;
    uint control2;
}
static assert(TxPolicy.sizeof == 60);

struct TxConfirm
{
    uint[3] unused;
    ushort done;
    uint status;
}
static assert(TxConfirm.status.offsetof == 16);

struct TxHardware
{
    TxConfirm* confirm;
    uint magic;
    uint next_frame, next_part;
    uint unused;
    uint start;
    uint end;
    uint length;
    uint[6] unused2;
    uint acknowledge;
    uint control;
    uint status;
}
static assert(TxHardware.acknowledge.offsetof == 56);

struct TxDescriptor
{
    void* next;
    hostdesc host;
    TxPolicy* policy;
    uint unused;
    ushort length;
    ubyte header_length;
    ubyte llc_length;
    ubyte trailer_length;
    ubyte[7] unused2;
    ubyte* buffer;
    TxHardware* hardware;
    ubyte[92] unused3;
    extern(C) void function(void* context, uint status) nothrow @nogc sent;    // only in management frames
    void* sent_context;
}
static assert(TxDescriptor.policy.offsetof == 84 && TxDescriptor.length.offsetof == 92 && TxDescriptor.buffer.offsetof == 104);
static assert(TxDescriptor.sent.offsetof == 204);

struct ChannelRequest
{
    ubyte band;
    ubyte width;
    ushort primary;
    ushort centre;
    ushort centre2;
    byte power;
}

struct ClientRequest
{
    uint partial_aid;
    ushort ampdu_length;
    ubyte[6] mac;
    ubyte ampdu_spacing;
    ubyte vif;
    byte rssi;
    uint[2] tsf;
    ubyte rate;
}
static assert(ClientRequest.vif.offsetof == 13 && ClientRequest.tsf.offsetof == 16);

struct KeyRequest
{
    enum ubyte ccmp = 2;

    ubyte index;
    ubyte sta;
    ubyte[2] unused;
    ubyte length;
    ubyte[3] unused2;
    align(4) ubyte[36] key;
    uint[2] counter;
    ubyte cipher;
    ubyte vif;
    ubyte spp;
    bool pairwise;
}
static assert(KeyRequest.key.offsetof == 8 && KeyRequest.counter.offsetof == 44 && KeyRequest.cipher.offsetof == 52 && KeyRequest.pairwise.offsetof == 55);

struct ScanRequest
{
    struct Channel
    {
        ushort frequency;
        ubyte band;
        ubyte passive;
        byte power;
    }

    Channel[42] channels;
    ubyte name_length;
    ubyte[33] name;
    ubyte[6] bssid = 0xFF;
    ubyte[6] source;
    uint unused;
    ushort elements_length;
    ubyte vif;
    ubyte channel_count;
    ubyte name_count;
    bool no_cck;
    bool joining;
    uint duration;      // in microseconds, for each channel
}
static assert(ScanRequest.Channel.sizeof == 6 && ScanRequest.name_length.offsetof == 252 && ScanRequest.bssid.offsetof == 286);
static assert(ScanRequest.source.offsetof == 292 && ScanRequest.elements_length.offsetof == 304 && ScanRequest.vif.offsetof == 306);
static assert(ScanRequest.channel_count.offsetof == 307 && ScanRequest.duration.offsetof == 312 && ScanRequest.sizeof == 316);

__gshared WifiRadio _radio = void;      // zeros until start(), so that 5 KB of initial values stay out of flash

// The only requests for other tasks that the host sends while it starts the library.
immutable HandlerEntry[2] _config_handlers = [
    HandlerEntry(config_request, &accept),
    HandlerEntry(channel_config_request, &accept),
];

immutable HandlerEntry[1] _station_handlers = [
    HandlerEntry(Mm.connection_lost, &connection_lost),
];

extern(C)
{
    extern __gshared VifInfo[NX_VIRT_DEV_MAX] vif_info_tab;
    extern __gshared StaInfo[STA_TABLE_LEN] sta_info_tab;
    extern __gshared ubyte[236] scan_probe_req_ie;
    extern __gshared ubyte[24] scan_env;

    void co_list_init(ListHead* list);
    void ke_evt_clear(uint events);
    void* ke_msg_alloc(ushort id, ubyte to, ubyte from, ushort length);
    void ke_msg_send(const(void)* message);
    void ke_msg_free(const(void)* memory);
    ubyte chan_ctxt_add(const(ChannelRequest)* request, ubyte* index);
    void chan_ctxt_link(ubyte vif, ubyte index);
    void chan_ctxt_unlink(ubyte vif);
    ubyte mm_sta_add(const(ClientRequest)* request, ubyte* sta, ubyte* hardware_sta);
    void mm_sta_del(ubyte sta);
    ubyte mm_sec_machwkey_wr(const(KeyRequest)* request);
    void tpc_update_vif_tx_power(VifInfo* vif, byte* power, ubyte* index);
    uint tpc_get_vif_tx_power_vs_rate(uint rate);
    bool txl_cntrl_tx_check(VifInfo* vif);
    bool txl_cntrl_push(TxDescriptor* frame, uint queue);
    void txl_cntrl_inc_pck_cnt();
    void txl_cfm_push(TxDescriptor* frame, uint status, uint queue);
    TxDescriptor* txl_frame_get(uint length);
    bool txl_frame_push(TxDescriptor* frame, ubyte queue);
    bool txl_cntrl_push_int(TxDescriptor* frame, ubyte queue);

    int accept(ushort id, void*, ubyte to, ubyte from)
    {
        ubyte* confirm = cast(ubyte*)ke_msg_alloc(cast(ushort)(id + 1), from, to, 1);
        *confirm = 0;
        ke_msg_send(confirm);
        return 0;
    }

    int connection_lost(ushort, void*, ubyte, ubyte)
    {
        _radio._links[station].beacons_lost = true;
        wifi_signal_ready();
        return 0;
    }

    void management_sent(void* context, uint status)
    {
        const slot = cast(ubyte)cast(size_t)context;
        if (_radio._frames[slot].state == State.given)
            _radio.finish(slot, (status & 1 << 23) != 0);
    }

    void pause_sent(void* context, uint)
    {
        // The library keeps these bits for the next frame in this buffer.
        (cast(TxHardware*)context).control = 0;
        ++pause_counts[1];
        _reserved = true;
        _paused();
    }

    void release_sent(void* context, uint)
    {
        (cast(TxHardware*)context).control = 0;
    }

    void beacon_sent(void* context, uint)
    {
        const link = cast(ubyte)cast(size_t)context;
        _radio._links[link].group_turn = cast(ubyte)_radio.waiting(link, everybody);
        wifi_signal_ready();
    }
}

// From what RateChoice gives. The library counts 1, 2, 5.5 and 11 Mb/s as 0 to 3, sent with the long preamble every receiver takes, and 6 to 54 Mb/s as 4 to 11.
uint tx_rate(uint rate, uint tries, bool short_guard = false) pure
{
    enum uint mixed = 2 << 11;
    if (rate & RateChoice.ht)
        return tries << 29 | mixed | (short_guard ? 0x200 : 0) | (rate & 7);
    static immutable ubyte[12] known = [2, 4, 11, 22, 12, 18, 24, 36, 48, 72, 96, 108];
    uint index;
    foreach (uint i, value; known)
        if (value == rate)
            index = i;
    return tries << 29 | (index < 4 ? 0x400 : 0) | index;
}

ushort frequency(ubyte number) pure
    => cast(ushort)(number == 14 ? 2484 : 2407 + number * 5);

ubyte channel_number(uint mhz) pure
    => mhz == 2484 ? 14 : mhz >= 2412 && mhz <= 2472 ? cast(ubyte)((mhz - 2407) / 5) : 0;
