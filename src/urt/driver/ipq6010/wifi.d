// The Wi-Fi driver for both radios, which share one processor, per Linux's ath11k core.c, mac.c and peer.c.
module urt.driver.ipq6010.wifi;

version (IPQ6010):

import urt.driver.ipq6010.commands;
import urt.driver.ipq6010.data;
import urt.driver.ipq6010.frames : SendOrder;
import urt.driver.ipq6010.htc : HtcEnd;
import urt.driver.ipq6010.htt : HttEvent;
import urt.driver.ipq6010.link;
import urt.driver.ipq6010.queues;
import urt.driver.ipq6010.radio;
import urt.driver.ipq6010.ring : address;
import urt.driver.ipq6010.umac : umac_rings, UmacRing;
import urt.driver.ipq6010.wcss;
import urt.driver.ipq6010.wlfw : WlfwStep;
import urt.driver.ipq6010.wmi : find, Tag, WmiEvent, WmiRadio, word;
import urt.driver.irq : irq_handler_set, irq_line_disable, irq_line_enable, irq_line_set_priority;
import urt.driver.qualcomm.peer : PeerDescription, radio_ability;
import urt.driver.qualcomm.qgic2 : irq_set_edge;
import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.wifi;
import urt.driver.wifi_radio;
import urt.log;
import urt.mem.alloc : alloc, free;

nothrow @nogc:

enum uint num_wifi = 2;
enum wifi_api = WifiApi.radio;
alias WifiRadio = QualcommRadio;
enum ushort wifi_default_ap_clients = wifi_max_ap_clients;
// The firmware takes 512 peers on each radio beside its own links, and the access point that the station joins is one. The access points share the rest.
enum ushort wifi_max_ap_clients = 511;
// The firmware has seventeen links for each radio, and the station and the monitor take one each.
enum ubyte wifi_max_aps = radio_links - 2;
enum ubyte wifi_max_aps_beside_sta = wifi_max_aps;
enum bool wifi_supports_apsta = true;
enum bool wifi_ap_follows_sta_channel = true;
enum bool wifi_selects_width = true;
enum bool wifi_selects_country = true;

struct RadioImages
{
    SplitImage processor, helper;
    const(ubyte)[] calibration;
}

// The board supplies the firmware and its factory data before a radio opens. The memory must stay valid.
void wifi_hw_set_images(RadioImages images)
{
    _chip.images = images;
}

ubyte wifi_hw_supported_bands(ubyte port) pure
    => cast(ubyte)(1 << (port ? WifiBand._5ghz : WifiBand._2_4ghz));

void wifi_hw_set_ready_callback(WifiReadyCallback callback)
{
    _ready = callback;
    if (callback)
        callback();
}

ref QualcommRadio wifi_radio(uint index)
    => _radios[index];

// Qualcomm's firmware picks the rates, bundles the frames we send, keeps them for sleeping clients and sends the beacons.
struct QualcommRadio
{
nothrow @nogc:

    enum uint access_points = radio_links - 2, peers = 1088;
    enum ubyte streams = 2;
    enum ushort clients = wifi_max_ap_clients;

    bool running;
    string error;

    bool settled() const
        => !_started;
    bool crowded() const
        => receive_room(_place) < 256;
    uint transmit_pending() const
        => _frames[_place].used;

    bool open(ref const RadioSettings settings, RadioEvents reports)
    {
        if (!settled || _chip.images.calibration.length < calibration_address + 12 || !_chip.images.processor.header.length)
            return false;
        _events = reports;
        _index = settings.index;
        _region = settings.region;
        _width_limit = settings.width_limit;
        set_power(settings.power);
        return true;
    }

    // The station keeps the factory address, and the others get locally administered ones.
    ubyte[6] address(uint link) const
    {
        const at = calibration_address + _index * 6;
        ubyte[6] mac = _chip.images.calibration[at .. at + 6];
        if (link != station_link)
            mac[0] = cast(ubyte)((mac[0] | 2) ^ link << 2);
        return mac;
    }

    void set_power(int dbm)
    {
        _power = cast(ubyte)(2 * (dbm <= 0 ? default_power : dbm > highest_power ? highest_power : dbm));
        if (running)
            command!radio_parameter(hardware, _index ? 4 : 3, _power);
    }

    bool start()
    {
        if (!_chip.start())
            return false;
        error = null;
        _started = true;
        return true;
    }

    // The links stay known to the firmware while the other radio keeps it running, but nothing uses them.
    void stop()
    {
        if (settled || _stopping)
            return;
        if (!running || !_radios[_index ^ 1]._started)
        {
            end(null);
            if (!_radios[_index ^ 1]._started)
                _chip.stop();
            return;
        }
        stop_scan();
        foreach (ref peer; _peers)
        {
            if (peer.queues && peer.link / radio_links == _place)
                remove_peer(peer.link % radio_links, peer.mac);
        }
        foreach (uint link; 0 .. radio_links)
        {
            if (!(_active >> link & 1))
                continue;
            lower_link(link);
            stop_link(link);
        }
        running = false;
        _stopping = true;
    }

    uint advance()
    {
        const delay = _chip.advance(this);
        if (!_started)
            return 0;
        if (_chip.stage == Stage.running && !running && !_stopping && !prepare())
            return 0;
        take_events();
        if (_stopping)
        {
            if (!_active && !_clients)
                end(null);
            return settled ? 0 : 10;
        }
        if (!running)
            return delay;

        ushort peer;
        for (uint item; running && (item = next_received(_place, peer)) != no_item;)
        {
            Received info;
            info.peer = peer;
            if (describe_item(item, info))
                _events.received(info, item);
            else
                recycle_item(item);
        }
        publish_buffers();
        bool acknowledged;
        for (int slot; running && (slot = _frames[_place].next_sent(acknowledged)) >= 0;)
            _events.sent(slot, acknowledged);
        return delay;
    }

    Ability ability() const
        => radio_ability(hardware.ht, hardware.vht, _index != 0, _width_limit);

    void create_link(uint link)
    {
        const mac = address(link);
        if (!(_created >> link & 1))
        {
            _created |= 1u << link;
            command!(urt.driver.ipq6010.commands.create_link)(hardware, number(link), link == station_link ? LinkKind.station : link == monitor_link ? LinkKind.monitor : LinkKind.access_point, mac);
            if (is_ap(link))
                command!create_peer(number(link), mac);
        }
        // Both sides of the hardware handle Ethernet frames.
        static immutable uint[2][3] common = [[34, streams], [48, Encapsulation.ethernet], [91, Encapsulation.ethernet]];
        foreach (ref setting; common)
            command!link_parameter(number(link), setting[0], setting[1]);
        static immutable uint[4][4] classes = [[15, 1023, 3, 0], [15, 1023, 7, 0], [7, 15, 2, 3008], [3, 7, 2, 1504]];
        command!access_parameters(number(link), classes[]);
        if (link == station_link)
            command!stay_awake(number(link));
        if (!is_ap(link))
            return;
        static immutable uint[2][5] settings = [[3, 100], [13, 1], [40, 60], [41, 90], [42, 120]];
        foreach (ref setting; settings)
            command!link_parameter(number(link), setting[0], setting[1]);
        // Nobody acknowledges a broadcast, so they go at the slowest rate: 1 Mbps, or 6 at 5 GHz.
        const uint slowest = _index ? 0x03 : 0x43;
        command!link_parameter(number(link), 35, slowest);
        command!link_parameter(number(link), 36, slowest);
    }

    void start_link(uint link, ref const LinkSettings settings)
    {
        _active |= 1u << link;
        _interval[link] = settings.interval;
        _dtim_period[link] = settings.dtim_period;
        const most = settings.limit > antenna_gain ? settings.limit - antenna_gain : 0;
        command!(urt.driver.ipq6010.commands.start_link)(hardware, number(link), settings, 2 * (most < highest_power ? most : highest_power));
    }

    void stop_link(uint link)
    {
        command!(urt.driver.ipq6010.commands.stop_link)(number(link));
    }

    void raise_link(uint link, uint id, ref const ubyte[6] bssid)
    {
        if (is_ap(link))
        {
            _raised |= 1u << link;
            send_beacon(link);
        }
        command!(urt.driver.ipq6010.commands.raise_link)(number(link), id, bssid);
    }

    void lower_link(uint link)
    {
        _raised &= ~(1u << link);
        command!(urt.driver.ipq6010.commands.lower_link)(number(link));
    }

    void set_beacon(uint link, scope const(ubyte)[] frame, size_t tim)
    {
        auto b = &_beacons[link - first_ap_link];
        assert(frame.length <= b.frame.length, "beacon too long");
        b.frame[0 .. frame.length] = frame[];
        b.length = cast(ushort)frame.length;
        b.tim = cast(ushort)tim;
        if (_raised >> link & 1)
            send_beacon(link);
    }

    void add_peer(uint link, ref const ubyte[6] mac)
    {
        command!create_peer(number(link), mac);
    }

    void remove_peer(uint link, ref const ubyte[6] mac)
    {
        command!flush_peer(number(link), mac);
        command!delete_peer(number(link), mac);
    }

    void set_peer(uint link, ref const ubyte[6] mac, uint id, uint capability, scope const(ubyte)[] rates, ref const Ability ability, WifiBandwidth width, bool secured)
    {
        const described = PeerDescription(number(link), _index != 0, mac, id, capability, rates, ability, width, secured);
        command!associate_peer(described);
    }

    void authorise(uint link, ref const ubyte[6] mac)
    {
        command!authorise_peer(number(link), mac);
    }

    bool install_key(uint link, ref const ubyte[6] mac, uint key_index, bool group, scope const(ubyte)[] key)
    {
        if (key.length != 16)
            return false;
        const ubyte[16] copy = key[0 .. 16];
        return command!(urt.driver.ipq6010.commands.install_key)(number(link), mac, key_index, group, copy);
    }

    // The firmware encrypts as soon as a peer has its key, so nothing has to be marked as plain.
    int transmit(uint link, scope const(ubyte)[] frame, Encapsulation type, bool plain, uint tid)
    {
        const managing = type == Encapsulation.management;
        if (!running || !managing && (type != Encapsulation.ethernet || !send_room))
            return -1;
        auto frames = &_frames[_place];
        uint memory;
        const slot = frames.put(frame, managing || plain, memory);
        if (slot < 0)
            return -1;
        const global = _place * send_slots + slot;
        if (managing)
        {
            if (!command!send_management(number(link), global, memory, frame))
                frames.finish(slot, false);
            return slot;
        }
        const station = link == station_link;
        const order = SendOrder(memory, cast(ushort)frame.length, cast(ushort)global, _place, hardware.id, cast(ubyte)number(link), cast(ubyte)tid, station, station ? _joined.hardware_id : ushort(0), station ? _joined.hash : ushort(0));
        send_frame(order);
        return slot;
    }

    void describe(uint item, ref Received info)
    {
        describe_item(item, info);
    }

    void header(uint item, ref ubyte[32] dst)
    {
        item_header(item, dst);
    }

    void unpack(uint item, scope void delegate(const(ubyte)[] packet) nothrow @nogc take)
    {
        unpack_item(item, take);
    }

    void recycle(uint item)
    {
        recycle_item(item);
        publish_buffers();
    }

    bool start_scan(ref const WifiScanConfig config)
        => command!(urt.driver.ipq6010.commands.start_scan)(hardware, number(station_link), *_region, config);

    void stop_scan()
    {
        command!(urt.driver.ipq6010.commands.stop_scan)(hardware, number(station_link));
    }


private:

    RadioEvents _events;
    const(WifiRegion)* _region;
    WifiBandwidth _width_limit;
    ubyte _index, _power;
    ubyte _place;               // in the firmware's own list, which decides which radio has which band
    bool _started, _stopping;
    uint _created, _active, _raised;    // one bit for each link
    uint _clients;
    Peer _joined;               // the access point of the station
    Messages _messages;
    ushort[radio_links] _interval, _dtim_period;
    Beacon[access_points] _beacons;

    ref const(WmiRadio) hardware() const
        => radio_description().radios[_place];

    uint number(uint link) const
        => _place * radio_links + link;

    // Writes one command and sends it. False if there was nothing to send, or no room.
    bool command(alias write, Args...)(auto ref const Args args)
    {
        const end = cast(HtcEnd)(HtcEnd.control + _place);
        auto message = radio_message(end);
        if (!message.ptr)
        {
            _chip.fault = "firmware stopped taking commands";
            return false;
        }
        const length = write(message, args);
        if (length)
            radio_send(end, length);
        return length != 0;
    }

    bool prepare()
    {
        running = (hardware.bands & 1 << _index) != 0;
        if (!running)
        {
            end("firmware has no radio for this band");
            return false;
        }
        const uint[2][6] settings = [[1, hardware.transmit_chains], [2, hardware.receive_chains], [34, 1], [10, 1], [35, 0], [_index ? 4 : 3, _power]];
        foreach (ref setting; settings)
            command!radio_parameter(hardware, setting[0], setting[1]);
        command!scan_channels(hardware, *_region, antenna_gain);
        return true;
    }

    void send_beacon(uint link)
    {
        const b = &_beacons[link - first_ap_link];
        command!(urt.driver.ipq6010.commands.set_beacon)(number(link), b.frame[0 .. b.length], b.tim);
    }

    // The radio is off from here on, by itself if there is a reason.
    void end(string reason)
    {
        error = reason;
        running = _started = _stopping = false;
        _messages.length = 0;
    }

    void forget()
    {
        _created = _active = _raised = _clients = 0;
        _joined = Peer.init;
    }

    void take_events()
    {
        for (size_t at; at < _messages.length;)
        {
            const size = word(_messages.memory[at .. at + 4], 0);
            const message = _messages.memory[at + 8 .. at + 8 + size];
            if (_messages.memory[at + 4])
                take_peer(message);
            else
                take_event(word(message, 0) & 0xff_ffff, message[4 .. $]);
            at += Messages.padded(size);
        }
        _messages.length = 0;
    }

    void take_event(uint id, const(ubyte)[] event)
    {
        switch (id)
        {
            case WmiEvent.scan:
                bool complete;
                if (!scan_over(event, complete) || !running)
                    break;
                if (!complete)
                    log_info("wifi", "radio ", _index, " ended a scan early");
                _events.scan_done(complete);
                break;
            case WmiEvent.link_started:
                const part = find(event, Tag.link_started);
                const link = word(part, 0) % radio_links;
                const ok = part.length >= 16 && !word(part, 3);
                if (!running)
                    break;
                if (ok)
                    settle(link);
                else
                    _active &= ~(1u << link);
                _events.link_started(link, ok);
                break;
            case WmiEvent.link_stopped:
                const link = word(find(event, Tag.link_stopped), 0) % radio_links;
                _active &= ~(1u << link);
                if (running)
                    _events.link_stopped(link);
                break;
            case WmiEvent.peer_lost:
                const part = find(event, Tag.peer_lost);
                if (running && part.length >= 6)
                    _events.peer_lost(part[0 .. 6]);
                break;
            case WmiEvent.roam:
                enum uint beacons_missed = 2;
                const part = find(event, Tag.roam);
                if (running && word(part, 1) == beacons_missed)
                    _events.beacons_lost(word(part, 0) % radio_links);
                break;
            case WmiEvent.management:
                ubyte channel;
                uint level;
                const frame = management_frame(event, channel, level);
                if (!running || frame.length < management_header)
                    break;
                if (!take_bundling(frame))
                    _events.management(frame, above_noise(level), channel);
                break;
            default:
                break;
        }
    }

    // Takes effect only on a started link.
    void settle(uint link)
    {
        if (link == monitor_link)
            return;
        command!link_parameter(number(link), 3, _interval[link]);
        command!link_parameter(number(link), 13, _dtim_period[link]);
        command!link_parameter(number(link), 7, _index ? 2 : 1);
    }

    void take_peer(const(ubyte)[] message)
    {
        const first = word(message, 0), id = first >> 16, link = (first >> 8 & 0xff) % radio_links;
        if (id >= _peers.length)
            return;
        auto peer = &_peers[id];
        if ((first & 0xff) == HttEvent.peer_removed)
        {
            if (!peer.known)
                return;
            const reported = peer.queues !is null;
            retired_queues.add(peer.queues, umac_rings[UmacRing.queue_command]);
            *peer = Peer.init;
            if (!reported)
                return;
            --_clients;
            if (running)
                _events.peer_removed(id);
            return;
        }
        if (message.length < 16 || peer.known)
            return;
        peer.known = true;
        peer.mac = message[4 .. 10];
        peer.link = cast(ubyte)(first >> 8);
        peer.hardware_id = cast(ushort)(word(message, 2) >> 16);
        peer.hash = cast(ushort)word(message, 3);
        // An access point is a peer of its own.
        if (peer.mac == address(link))
            return;
        peer.queues = allocate_queues();
        if (!peer.queues)
        {
            remove_peer(link, peer.mac);
            if (running)
                _events.peer_added(link, peer.mac, id, false);
            return;
        }
        ++_clients;
        enum uint routing = 0x13, hashed = 1, first_ring = 1 << 1;
        command!route_peer(number(link), peer.mac, routing, hashed | first_ring);
        foreach (uint i, ref queue; peer.queues.queues)
            command!receive_queue(number(link), peer.mac, PeerQueues.tid(i), .address(queue.ptr), 1);
        if (link == station_link)
            _joined = *peer;
        if (running)
            _events.peer_added(link, peer.mac, id, true);
    }

    // Answers a peer that wants to bundle its frames, and the hardware puts those in order. False if the frame is about something else.
    bool take_bundling(scope const(ubyte)[] frame)
    {
        enum ubyte action = 0xd0, block_ack = 3, ask = 0, answer = 1, end = 2;
        if (frame[0] != action || frame.length < management_header + 6 || frame[24] != block_ack)
            return false;
        Peer* peer;
        foreach (ref p; _peers)
        {
            if (!p.queues || p.link / radio_links != _place || p.mac[] != frame[10 .. 16])
                continue;
            const ours = address(p.link % radio_links);
            if (ours[] == frame[4 .. 10])
                peer = &p;
        }
        if (!peer)
            return true;
        auto commands = &umac_rings[UmacRing.queue_command];
        const link = peer.link % radio_links;
        if (frame[25] == end)
        {
            const parameters = frame[26] | frame[27] << 8, tid = parameters >> 12;
            enum uint by_sender = 1 << 11;
            if (parameters & by_sender && tid < no_tid)
                change_window(link, *peer, tid, 1, 0);
            return true;
        }
        if (frame[25] != ask || frame.length < management_header + 9)
            return true;

        enum uint most = 64, refused = 37;
        const parameters = frame[27] | frame[28] << 8, tid = parameters >> 2 & 0xf, wanted = parameters >> 6;
        const window = !wanted || wanted > most ? most : wanted;
        const ok = tid < no_tid && change_window(link, *peer, tid, window, (frame[31] | frame[32] << 8) >> 4);
        ubyte[management_header + 9] reply = 0;
        reply[0] = action;
        reply[4 .. 10] = frame[10 .. 16];
        reply[10 .. 16] = frame[4 .. 10];
        reply[16 .. 22] = frame[16 .. 22];
        const agreed = parameters & 0x3f | window << 6;
        const ubyte[9] contents = [block_ack, answer, frame[26], ok ? 0 : refused, 0, cast(ubyte)agreed, cast(ubyte)(agreed >> 8), frame[29], frame[30]];
        reply[24 .. 33] = contents;
        transmit(link, reply[], Encapsulation.management, false, 16);
        return true;
    }

    bool change_window(uint link, ref Peer peer, uint tid, uint window, uint sequence)
    {
        auto queue = &peer.queues.queues[tid];
        return resize_queue(umac_rings[UmacRing.queue_command], *queue, window, sequence)
            && command!receive_queue(number(link), peer.mac, tid, .address(queue.ptr), window);
    }
}


private:

enum uint radio_links = 17;
enum ubyte default_power = 10, highest_power = 20, antenna_gain = 4;
enum size_t calibration_address = 0xe;

struct Peer
{
    ubyte[6] mac;
    ubyte link;                 // as the firmware counts them
    bool known;
    ushort hardware_id, hash;
    PeerQueues* queues;
}

struct Beacon
{
    ubyte[432] frame;
    ushort length, tim;
}

// What the firmware reported and this radio has yet to handle, each with its length and kind in front. It grows to the most that ever waited.
struct Messages
{
nothrow @nogc:

    ubyte[] memory;
    size_t length;

    static size_t padded(size_t size)
        => (size + 8 + 7) & ~size_t(7);

    void add(const(ubyte)[] message, bool peer)
    {
        const size = padded(message.length);
        if (length + size > memory.length)
        {
            auto larger = cast(ubyte[])alloc(2 * memory.length + size);
            if (!larger.ptr)
            {
                _chip.fault = "no memory for events";
                return;
            }
            larger[0 .. length] = memory[0 .. length];
            free(memory);
            memory = larger;
        }
        auto entry = memory[length .. length + size];
        foreach (i; 0 .. 4)
            entry[i] = cast(ubyte)(message.length >> i * 8);
        entry[4] = peer;
        entry[8 .. 8 + message.length] = message[];
        length += size;
    }
}

enum Stage : ubyte { off, processor, firmware, services, running, failed }

// The processor and the hardware that both radios use.
struct Chip
{
nothrow @nogc:

    Stage stage;
    RadioImages images;
    string fault;

    bool start()
    {
        if (stage == Stage.failed)
            stop();
        if (stage != Stage.off)
            return true;
        fault = null;
        foreach (ref memory; _frames)
        {
            if (!memory.start())
                return false;
        }
        const problem = wcss_start(images.helper, images.processor);
        if (problem)
        {
            log_error("wifi", "the radio processor did not start, error ", cast(uint)problem, ", secure firmware ", wcss_secure_error);
            return false;
        }
        next(Stage.processor, 2000);
        return true;
    }

    void stop()
    {
        foreach (line; lines)
            irq_line_disable(line);
        wcss_stop();
        link_stop();
        forget_frames();
        foreach (ref peer; _peers)
        {
            if (peer.queues)
                release(peer.queues);
            peer = Peer.init;
        }
        foreach (ref radio; _radios)
            radio.forget();
        stage = Stage.off;
    }

    // Returns the most milliseconds to wait before the next call.
    uint advance(ref const QualcommRadio caller)
    {
        if (stage == Stage.off || stage == Stage.failed)
            return 0;
        if (wcss_state() == WcssState.crashed)
            return fail("firmware crashed");
        if (fault)
            return fail(fault);
        if (stage != Stage.running && GenericTimer.from_cpu().read() > _deadline)
            return fail("radio processor did not finish starting");
        final switch (stage)
        {
            case Stage.off, Stage.failed:
                break;
            case Stage.processor:
                if (wcss_state() == WcssState.running)
                    next(Stage.firmware, 5000);
                return 5;
            case Stage.firmware:
                link_service();
                if (link_failed() || radio_firmware().step == WlfwStep.failed)
                    return fail("firmware refused its data");
                if (radio_firmware().step == WlfwStep.identified && !radio_load(images.calibration, images.calibration))
                    return fail("factory data does not fit");
                if (radio_firmware().step != WlfwStep.operating)
                    return 2;
                if (!radio_start(&received))
                    return fail("no memory for the radios");
                next(Stage.services, 3000);
                return 1;
            case Stage.services:
                radio_service();
                if (!radio_open())
                    return 2;
                foreach (line; lines)
                {
                    irq_handler_set(line, &interrupted);
                    irq_set_edge(line);
                    irq_line_set_priority(line, 0xa0);
                    irq_line_enable(line);
                }
                foreach (i, ref radio; _radios)
                    radio._place = place_of(i != 0);
                stage = Stage.running;
                wake();
                return 1;
            case Stage.running:
                if (link_pending())
                    link_service();
                radio_service();
                const more = sort_received();
                sort_sent(_frames);
                foreach (ref radio; _radios)
                {
                    if (!radio._started)
                        drop(radio);
                    else if (&radio !is &caller && (radio._messages.length || has_received(radio._place) || _frames[radio._place].has_sent))
                        wake();
                }
                return more ? 0 : 1000;
        }
        return 0;
    }


private:

    ulong _deadline;

    void next(Stage value, uint limit)
    {
        stage = value;
        const timer = GenericTimer.from_cpu();
        _deadline = timer.read() + timer.ticks_at(limit * 1_000_000UL);
    }

    uint fail(string reason)
    {
        log_error("wifi", "radios stopped, ", reason, wcss_state() == WcssState.crashed ? ", " : "", wcss_state() == WcssState.crashed ? wcss_crash_reason() : "");
        stop();
        foreach (ref radio; _radios)
        {
            if (radio._started)
                radio.end(reason);
        }
        return 0;
    }

    // What arrives for a radio that is off.
    void drop(ref QualcommRadio radio)
    {
        ushort peer;
        for (uint item; (item = next_received(radio._place, peer)) != no_item;)
            recycle_item(item);
        publish_buffers();
        bool acknowledged;
        while (_frames[radio._place].next_sent(acknowledged) >= 0) {}
    }
}

// Interrupts for: messages, received frames, refused frames, sent frames, frames that a radio gave up on, and the receive queues.
static immutable ushort[9] lines = [32 + 315, 32 + 314, 32 + 235, 32 + 291, 32 + 290, 32 + 157, 32 + 177, 32 + 178, 32 + 289];

__gshared Chip _chip;
__gshared QualcommRadio[num_wifi] _radios;
__gshared SendMemory[num_wifi] _frames;
__gshared Peer[QualcommRadio.peers] _peers;
__gshared WifiReadyCallback _ready;

void interrupted(uint)
{
    wake();
}

void wake()
{
    if (_ready)
        _ready();
}

// Passes each message on to the radio that it concerns.
void received(HtcEnd from, const(ubyte)[] message)
{
    if (_chip.stage != Stage.running)
        return;
    uint place;     // in the firmware's list
    if (from == HtcEnd.data)
    {
        const first = word(message, 0), kind = first & 0xff;
        if (kind != HttEvent.peer_added && kind != HttEvent.peer_removed)
            return;
        place = (first >> 8 & 0xff) / radio_links;
    }
    else
    {
        if (message.length < 4)
            return;
        const event = message[4 .. $];
        switch (word(message, 0) & 0xff_ffff)
        {
            case WmiEvent.management_sent:
                const part = find(event, Tag.management_sent);
                const slot = word(part, 0);
                if (slot_radio(slot) < _frames.length)
                    _frames[slot_radio(slot)].finish(slot, !word(part, 1));
                return;
            case WmiEvent.management:
                const number = word(find(event, Tag.management), 0);
                place = place_of(number > 14);
                break;
            case WmiEvent.scan:
                place = word(find(event, Tag.scan_event), 5) / radio_links;
                break;
            case WmiEvent.link_started:
                place = word(find(event, Tag.link_started), 0) / radio_links;
                break;
            case WmiEvent.link_stopped:
                place = word(find(event, Tag.link_stopped), 0) / radio_links;
                break;
            case WmiEvent.roam:
                place = word(find(event, Tag.roam), 0) / radio_links;
                break;
            case WmiEvent.peer_lost:
                const mac = find(event, Tag.peer_lost);
                foreach (ref peer; _peers)
                {
                    if (mac.length >= 6 && peer.known && peer.mac == mac[0 .. 6])
                        place = peer.link / radio_links;
                }
                break;
            default:
                return;
        }
    }
    foreach (ref radio; _radios)
    {
        if (radio._started && radio._place == place && (radio.running || radio._stopping))
            radio._messages.add(message, from == HtcEnd.data);
    }
}

// Where the firmware lists the radio of this band.
ubyte place_of(bool high)
{
    const described = &radio_description();
    return described.radio_count == 2 && described.radios[1].bands >> high & 1 ? 1 : 0;
}

static assert(check_radio!QualcommRadio);
