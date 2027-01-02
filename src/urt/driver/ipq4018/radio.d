module urt.driver.ipq4018.radio;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.ipq4018.firmware : max_message, parse_firmware, RadioFirmware, RadioLoader, SwapSegment, unpack_swap;
import urt.driver.ipq4018.link : BootStep, stop_step;
import urt.driver.qualcomm.dma : barrier;
import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.wifi_radio : Encapsulation, no_tid, Received;

nothrow @nogc:

/// Interfaces the firmware runs on each radio.
enum uint radio_links = 16;

enum uint num_radios = 2;

/// Received frames one radio can hold.
enum uint receive_buffers = 1023;

/// The level below which the radio hears nothing, in dBm. It measures upwards from here.
enum byte noise_floor = -95;

struct RadioImages
{
    const(ubyte)[] firmware, calibration, board;
}

// The link layer above one radio. Everything arrives from inside advance().
struct RadioSink
{
    void delegate(uint id, const(uint)[] words) nothrow @nogc event;
    // Takes ownership of the item, which goes back through unpack() or recycle().
    void delegate(ref const Received info, uint item) nothrow @nogc frame;
    // A window of zero ends the session.
    void delegate(uint peer, uint tid, uint window) nothrow @nogc session;
    void delegate(uint slot, uint status) nothrow @nogc sent;
    void delegate(uint peer, uint vdev, const(ubyte)[] mac) nothrow @nogc mapped;
    void delegate(uint peer) nothrow @nogc unmapped;
}

byte above_noise(uint level) pure
    => cast(byte)(noise_floor + (level < 95 ? level : 95));

// Starts one QCA4019 radio, then carries commands and frames; advance() returns a delay in ms, zero if work remains or it stopped.
struct RadioBoot
{
    nothrow @nogc:

    alias Step = BootStep;

    Step step;
    string error;
    bool suspended, clocked;
    ubyte data_endpoint, control_endpoint;
    uint[80] service;
    uint service_length;
    bool firmware_ready, data_ready;
    RadioLoader loader;

    bool start(uint radio, RadioImages images, RadioSink sink)
    {
        if (radio >= num_radios || _memory || !settled)
            return false;
        this = RadioBoot.init;
        _radio = radio;
        _sink = sink;
        _memory = cast(Memory*)allocate(Memory.sizeof);
        if (!_memory)
            return false;
        if (!prepare(images))
        {
            free_memory();
            return false;
        }
        step = Step.clocks;
        return true;
    }

    // A stopped radio has no clock, and touching its registers then stalls the CPU.
    bool powered() const
        => step >= Step.initialise && step <= Step.running;

    uint ht_ability() const
        => service[22];
    uint vht_ability() const
        => service[23];
    uint chains() const
        => service[21];

    // Queues one firmware command. Commands leave in order, as fast as the firmware grants credits.
    bool command(uint id, scope const(uint)[] words)
    {
        if (!powered)
            return false;
        const size = cast(uint)words.length * 4 + 12;
        if (_enqueued - _posted + _commands.pending() >= command_slots - 1 || size > command_size)
        {
            _fault = "firmware stopped taking commands";
            return false;
        }
        const slot = _enqueued % command_slots;
        auto message = cast(uint*)_memory.outgoing[slot].ptr;
        volatileStore(message, uint(control_endpoint) | 1 << 8 | (size - 8) << 16);
        volatileStore(message + 2, id);
        foreach (i, word; words)
            volatileStore(message + 3 + i, word);
        _lengths[slot] = cast(ushort)size;
        ++_enqueued;
        flush();
        return true;
    }

    // Returns the slot that the completion names, or a negative number when no slot is free.
    int transmit(uint vdev, scope const(ubyte)[] frame, Encapsulation type, bool plain, uint tid)
    {
        if (!powered)
            return -1;
        const bool management = type == Encapsulation.management;
        if (frame.length > transmit_size - transmit_offset || _data_out.pending() >= _data_out.entries - 1)
            return -1;
        uint slot = _transmit_next, tried;
        // Management always finds room, so a full queue cannot hold up a join or a key exchange.
        const available = management || plain ? transmit_slots : transmit_slots - 16;
        if (!management && !plain && _transmit_used >= available)
            return -1;
        while (_transmit_busy[slot / 32] & 1u << slot % 32)
        {
            slot = (slot + 1) % transmit_slots;
            if (++tried == transmit_slots)
                return -1;
        }
        _transmit_busy[slot / 32] |= 1u << slot % 32;
        _transmit_next = (slot + 1) % transmit_slots;
        ++_transmit_used;

        auto buffer = _transmit.ptr + slot * transmit_size;
        auto words = cast(uint*)buffer;
        const source = address(buffer + transmit_offset), length = cast(uint)frame.length;
        buffer[transmit_offset .. transmit_offset + length] = frame[];
        uint size;
        if (management)
        {
            const uint[14] message = [7, source, slot, length, vdev, 0, 0, 0, 0, 0, 0, 0, 0, 0];
            foreach (i, word; message)
                volatileStore(words + 2 + i, word);
            const head = length < 32 ? length : 32;
            buffer[28 .. 28 + head] = frame[0 .. head];
            size = message.sizeof;
        }
        else
        {
            enum uint postponed = 1 << 11;
            auto fragments = cast(uint*)(_descriptors.ptr + slot * descriptor);
            foreach (i; 0 .. descriptor / 4)
                volatileStore(fragments + i, i == 4 ? source : i == 5 ? length << 16 : 0);
            const prefetch = ((length < 50 ? length : 50) + 3) & ~3u;
            const flags = type << 5 | (type == Encapsulation.raw ? 1 : 0) | (plain ? 4 : 0);
            volatileStore(words + 2, 1 | flags << 8 | (vdev | tid << 6 | postponed) << 16);
            volatileStore(words + 3, length | slot << 16);
            volatileStore(words + 4, address(fragments));
            volatileStore(words + 5, 0xffffu);
            foreach (i; 0 .. prefetch / 4)
                volatileStore(words + 6 + i, volatileLoad(cast(uint*)(buffer + transmit_offset) + i));
            size = 16 + prefetch;
        }
        volatileStore(words, uint(data_endpoint) | size << 16);
        volatileStore(words + 1, uint(_data_sequence++) << 8);
        _data_out.send(address(words), size + 8, 0);
        return slot;
    }

    // Snapshot before unpack recycles the first MPDU descriptor.
    void header(uint item, ref ubyte[32] dst)
    {
        auto src = cast(ubyte*)item + 59 * 4;
        foreach (i; 0 .. dst.length)
            dst[i] = volatileLoad(src + i);
    }

    // Only the last packet of a frame says whether the whole of it arrived intact.
    bool describe(uint item, ref Received info)
    {
        auto buffer = cast(uint*)item;
        uint flags;
        for (uint at = item; at; at = volatileLoad(cast(uint*)at + link_word))
            flags |= volatileLoad(cast(uint*)at + 1);
        info.raw = (volatileLoad(buffer + 8) >> 8 & 3) == 0;
        info.group = (volatileLoad(buffer + 60) & 1) != 0;
        // What a sender the radio does not know sends comes as it was on the air.
        info.stranger = info.raw && (flags & unknown_sender) != 0;
        if (flags & damaged || (!info.raw && flags & undecrypted))
            return false;
        if (!info.raw && flags & not_data)
            return false;
        const start = volatileLoad(buffer + 3), second = volatileLoad(buffer + 5);
        info.encryption = start >> 28;
        info.retry = (start >> 14 & 1) != 0;
        info.sequence = start >> 16 & 0xfff;
        info.packet_number = volatileLoad(buffer + 4) | ulong(second & 0xffff) << 32;
        const uint tid = second >> 28;
        info.tid = flags & 1 << 6 || tid >= no_tid ? no_tid : cast(ubyte)tid;
        if (info.raw || !volatileLoad(buffer + link_word))
            return true;
        // A single packet passed off as a bundle begins with its LLC header where an address belongs.
        static immutable ubyte[6] llc = [0xaa, 0xaa, 0x03, 0, 0, 0];
        return (cast(const(ubyte)*)buffer)[300 + padding(buffer) .. 306 + padding(buffer)] != llc;
    }

    // Hands over each packet of a received frame, then gives the buffers back to the radio.
    void unpack(uint item, scope void delegate(const(ubyte)[] packet) nothrow @nogc take)
    {
        for (uint at = item; at; at = volatileLoad(cast(uint*)at + link_word))
        {
            auto buffer = cast(uint*)at;
            const format = volatileLoad(buffer + 8) >> 8 & 3;
            uint length = volatileLoad(buffer + 6) & 0x3fff, start = 300;
            // A raw frame still ends in its checksum.
            if (format == 0)
                length = length > 4 ? length - 4 : 0;
            else
                start += padding(buffer);
            if ((format & 1) || length < 10 || start + length > receive_buffer)
                continue;
            _bounce[0 .. length] = (cast(const(ubyte)*)buffer)[start .. start + length];
            take(_bounce[0 .. length]);
        }
        recycle(item);
    }

    void recycle(uint item)
    {
        while (item)
        {
            const next = volatileLoad(cast(uint*)item + link_word);
            post_receive(item);
            item = next;
        }
    }

    // How many frames the radio can still take in before the link layer gives some back.
    uint receive_room() const
        => receive_buffers - _held;

    // The firmware fetches the beacon itself, some time after it takes the command.
    void beacon(uint vdev, scope const(ubyte)[] frame, bool group_waiting)
    {
        // A late beacon is worth less than whatever is holding up the queue.
        if (_enqueued - _posted > radio_links + 8 || frame.length > _memory.beacons[0].length)
            return;
        auto buffer = _memory.beacons[_beacon_next++ % _memory.beacons.length].ptr;
        buffer[0 .. frame.length] = frame[];
        barrier();
        const uint[7] words = [vdev, cast(uint)frame.length, address(buffer), 0, 0x80, group_waiting ? 3 : 1, 0];
        command(0x902d, words);
    }

    // Clears what already happened, so that anything later raises the line again once it is armed.
    void acknowledge()
    {
        if (!clocked)
            return;
        static immutable ubyte[3] inward = [1, 2, 5];
        foreach (pipe; inward)
        {
            write(ce(pipe) + 0x30, 0x1f);
            set(ce(pipe) + ce_host_interrupts, 1);
        }
    }

    void arm()
    {
        if (!clocked)
            return;
        write(radio_base + interrupt_clear, interrupt_sources);
        write(radio_base + interrupt_enable, interrupt_sources);
        read(radio_base + interrupt_enable);
    }

    // Safe from an interrupt.
    void silence()
    {
        mask_interrupts();
    }

    uint transmit_pending() const
        => _transmit_used;

    bool settled() const
        => step == Step.idle || step == Step.stopped || step == Step.failed;

    bool reusable() const
        => settled && !_memory;

    // A cold core must reach release before it can be halted.
    void stop()
    {
        if (settled)
            return;
        _stop_requested = true;
        if (step == Step.halt || step == Step.assert_resets)
            _stopping = true;
        const target = stop_step(step);
        if (target == step)
            return;
        const uint[1] quiet = [1];
        next(target == Step.suspend && !command(suspend_command, quiet) ? Step.stop : target);
    }

    uint advance(const ref GenericTimer timer)
    {
        final switch (step)
        {
        case Step.idle:
        case Step.stopped:
        case Step.failed:
            return 0;

        case Step.running:
            if (!pump())
                return fail("firmware crashed");
            if (_fault)
                return fail(_fault);
            // Hung firmware goes quiet without reporting a crash.
            if (timer.read() > _deadline)
            {
                if (!_echoed)
                    return fail("firmware stopped answering");
                _echoed = false;
                ask_echo();
                expire(timer, 3000);
            }
            flush();
            if (_unfinished)
                return 0;
            const now = timer.read();
            return now < _deadline ? cast(uint)(timer.nanoseconds(_deadline - now) / 1_000_000) + 1 : 1;

        case Step.clocks:
            if (!_deadline)
            {
                write(tcsr + 0x4_9000 + _radio * 4, 0x4100_0000);
                write(tcsr + 0x5_7004, 0x0222_2222);
                set(gcc_block + 0xc, 1);
                set(gcc_block + 0x10, 1);
                expire(timer, 10);
            }
            if ((read(gcc_block + 0xc) | read(gcc_block + 0x10)) & (1u << 31))
                return wait(timer, "clock did not start");
            return next(read(gcc_block + reset_offset) & core_cold ? Step.core : Step.release);

        case Step.core:
            clear(gcc_block + reset_offset, core_cold);
            return next(Step.release);

        case Step.halt:
            if (!_deadline)
            {
                if (read(radio_base + 0x8_2030) != _radio)
                    return fail("unexpected core id");
                set(halt_request, 1);
                expire(timer, 10);
            }
            // Linux continues with the reset when an idle core leaves the bus halt unacknowledged.
            if (!(read(halt_request + 4) & 1) && timer.read() < _deadline)
                return 1;
            clocked = false;
            set(tcsr + 0x4_9000 + _radio * 4, core_clock_disable);
            return next(Step.assert_resets);

        case Step.assert_resets:
        {
            static immutable ubyte[5] order = [0, 2, 3, 4, 5];
            if (_index < order.length)
            {
                set(gcc_block + reset_offset, 1u << order[_index++]);
                return _index == order.length ? 10 : 1;
            }
            clear(halt_request, 1);
            clear(tcsr + 0x4_9000 + _radio * 4, core_clock_disable);
            if (_stopping)
            {
                clear(gcc_block + 0xc, 1);
                clear(gcc_block + 0x10, 1);
                free_memory();
                step = _failed ? Step.failed : Step.stopped;
                return 0;
            }
            clear(gcc_block + reset_offset, core_cold);
            return next(Step.release);
        }

        case Step.release:
            clocked = true;
            // The radio ROM reads the CPU clock divider from this scratch register.
            write(radio_base + 0x4_f014, read(gcc + 0x2_f020));
            foreach (bit; 2 .. 6)
                clear(gcc_block + reset_offset, 1u << bit);
            foreach (pipe; 0 .. 12)
            {
                clear(ce(pipe) + ce_host_interrupts, 0x1f);
                clear(ce(pipe) + 0x34, 0x7e0);
            }
            mask_interrupts();
            write(radio_base + firmware_indicator, 0x8000_0000);
            return next(_stop_requested ? Step.stop : Step.wait_ready);

        case Step.wait_ready:
            if (!_deadline)
                expire(timer, 3000);
            const indicator = read(radio_base + firmware_indicator);
            if (indicator != uint.max && (indicator & 1))
                return fail("radio reported a crash");
            if (indicator == uint.max || !(indicator & 2))
            {
                write(radio_base + interrupt_enable, interrupt_sources);
                return wait(timer, "radio did not become ready", 10);
            }
            mask_interrupts();
            if (!_restarted)
            {
                // Linux resets the core once more after its first start, before it loads anything.
                _restarted = true;
                return next(Step.halt);
            }
            return next(Step.pipes);

        case Step.pipes:
            _command.init_source(ce(0), _memory.command_ring, 256);
            _response.init_destination(ce(1), _memory.response_ring);
            _diag.init_source(ce(7), _memory.diag_source, diag_limit);
            _diag.init_destination(ce(7), _memory.diag_destination);
            _events.init_destination(ce(2), _memory.event_ring);
            _commands.init_source(ce(3), _memory.outgoing_ring, 2048);
            _data_out.init_source(ce(4), _memory.data_out_ring, 256);
            _data_in.init_destination(ce(5), _memory.data_in_ring);
            return next(Step.configure);

        case Step.configure:
            return configure_target(timer);

        case Step.request:
            _memory.words[0 .. 4] = 0;
            _memory.words[4] = bmi_get_target_info;
            _response.post(address(&_memory.words[0]));
            _command.send(address(&_memory.words[4]), 4, 0xfff);
            expire(timer, 3000);
            step = Step.reply;
            return 1;

        case Step.reply:
        {
            uint length;
            if (!_command.sent() || !_response.received(length))
                return wait(timer, "ROM loader did not answer");
            if (length < 12)
                return fail("short ROM loader reply");
            return next(Step.load);
        }

        case Step.load:
            foreach (_; 0 .. 32)
            {
                if (!_waiting)
                {
                    size_t expected;
                    const length = loader.next(_memory.message, expected);
                    if (!length)
                        return next(Step.ready);
                    _expects_reply = expected != 0;
                    if (_expects_reply)
                        _response.post(address(&_memory.words[0]));
                    _command.send(address(_memory.message.ptr), cast(uint)length, 0xfff);
                    _waiting = true;
                    expire(timer, 3000);
                }
                uint length;
                const spin = timer.read() + timer.ticks_at(50_000);
                while (_waiting)
                {
                    if (_command.sent() && (!_expects_reply || _response.received(length)))
                        _waiting = false;
                    else if (timer.read() >= spin)
                        return wait(timer, "ROM loader stopped answering");
                }
                if (!_expects_reply)
                    continue;
                const uint reply = volatileLoad(&_memory.words[0]);
                if (string problem = loader.accept((cast(const(ubyte)*)&reply)[0 .. length < 4 ? length : 4]))
                    return fail(problem);
            }
            return 1;

        case Step.ready:
        {
            if (!_deadline)
            {
                foreach (ref buffer; _memory.control)
                    _response.post(address(buffer.ptr));
                foreach (ref buffer; _memory.events)
                    _events.post(address(buffer.ptr));
                foreach (ref buffer; _memory.data_in)
                    _data_in.post(address(buffer.ptr));
                expire(timer, 5000);
            }
            const indicator = read(radio_base + firmware_indicator);
            if (indicator & 1)
                return fail("firmware crashed");
            uint length;
            if (!_response.received(length))
                return wait(timer, "firmware did not report ready", 5);
            auto words = cast(uint*)_response.buffer;
            const first = volatileLoad(words + 2);
            _response.post(_response.buffer);
            _granted = _credits = first >> 16;
            return (first & 0xffff) == 1 && length >= 16 ? next(Step.connect_data) : fail("unexpected first message");
        }

        case Step.connect_data:
            return connect(timer, 0x300, 1 << 3, data_endpoint, Step.connect_control);

        case Step.connect_control:
            return connect(timer, 0x100, _granted << 8, control_endpoint, Step.capabilities);

        case Step.capabilities:
            if (!_deadline)
            {
                static immutable uint[3] complete = [5, 0, 0];
                send_control(complete);
                expire(timer, 5000);
            }
            if (!pump())
                return fail("firmware crashed");
            return service_length ? next(Step.initialise) : wait(timer, "firmware did not report its capabilities", 5);

        case Step.initialise:
            if (!_deadline)
            {
                if (!send_init())
                    return fail("could not provide host memory");
                expire(timer, 5000);
            }
            if (!pump())
                return fail("firmware crashed");
            return firmware_ready ? next(Step.filter) : wait(timer, "firmware did not finish starting", 5);

        case Step.filter:
            // The firmware first acknowledges frames for any address, until an interface is added and removed.
            if (!_deadline)
            {
                const uint low = _address[0] | _address[1] << 8 | _address[2] << 16 | _address[3] << 24, high = _address[4] | _address[5] << 8;
                const uint[2] base = [low, high];
                const uint[5] create = [0, 2, 0, low, high];
                const uint[1] remove = [0];
                command(0x900e, base);
                command(0x9013, create);
                command(0x9014, remove);
                ask_echo();
                expire(timer, 3000);
            }
            if (!pump())
                return fail("firmware crashed");
            flush();
            return _echoed ? next(Step.data_path) : wait(timer, "receive filter was not set", 1);

        case Step.data_path:
            if (!_deadline)
            {
                if (!prepare_data_path())
                    return fail("no memory for the data path");
                expire(timer, 3000);
            }
            if (!pump())
                return fail("firmware crashed");
            if (_index < 4 && _data_out.sent() && (_index == 0 || data_ready))
                send_data_setup(_index++);
            return _index == 4 && _data_out.sent() ? next(Step.running) : wait(timer, "data path did not start", 5);

        case Step.suspend:
            if (!_deadline)
                expire(timer, 50);
            if (!pump())
                return next(Step.stop);
            flush();
            if (!suspended && timer.read() < _deadline)
                return 1;
            return next(Step.stop);

        case Step.stop:
            // Hold the radio in reset before its DMA memory is released.
            mask_interrupts();
            _stopping = true;
            return next(Step.halt);
        }
    }

private:

    enum uint gcc = 0x0180_0000, tcsr = 0x0190_0000;
    enum uint reset_offset = 0x8, core_cold = 1, core_clock_disable = 1 << 25;
    enum uint firmware_indicator = 0x4_f00c, interrupt_enable = 0x8_2008, interrupt_clear = 0x8_2010;
    enum uint interrupt_sources = 0x001f_ff00;
    enum uint diag_limit = 2048, bmi_get_target_info = 8;
    enum uint echo_marker = 0x4f57, echo_event = 0x9001;
    enum uint suspend_command = 0x9055, suspend_complete = 6;
    enum uint host_interest = 0x0040_0800;
    enum uint hi_option_flag2 = 51 * 4, hi_interconnect_state = 62 * 4, hi_early_alloc = 64 * 4;

    Memory* _memory;
    Pipe _command, _response, _diag, _events, _commands, _data_out, _data_in;
    ubyte[] _descriptors, _receive, _queue_state, _transmit;
    HostChunk[10] _chunks;
    uint _chunk_count, _credits, _enqueued, _posted;
    ushort[command_slots] _lengths;
    uint[transmit_slots / 32] _transmit_busy;
    uint _transmit_next, _transmit_used, _beacon_next;
    ubyte _sequence, _data_sequence;
    RadioSink _sink;
    string _fault;
    ulong _deadline;
    uint _radio, _index, _granted, _receive_next, _held;
    uint _interconnect, _diag_length;
    ubyte[] _swap;
    ubyte[6] _address;
    bool _echoed;
    bool _unfinished;       // more was waiting than one turn takes
    bool _restarted, _stop_requested, _stopping, _failed, _waiting, _expects_reply;

    void ask_echo()
    {
        const uint[1] marker = [echo_marker];
        command(0x9005, marker);
    }

    // Takes every waiting message. Returns false once the firmware has crashed.
    bool pump()
    {
        const indicator = read(radio_base + firmware_indicator);
        if (indicator & 1)
            return false;
        uint length;
        while (_response.received(length))
        {
            take_credits(_response.buffer, length);
            auto words = cast(uint*)_response.buffer;
            if (length >= 12 && !(volatileLoad(words) & 0xff) && (volatileLoad(words + 2) & 0xffff) == suspend_complete)
                suspended = true;
            _response.post(_response.buffer);
        }
        // Traffic can arrive as fast as it is taken, so the rest of the system gets its turn too.
        uint taken;
        for (; taken < pump_limit && _data_in.received(length); ++taken)
        {
            take_credits(_data_in.buffer, length);
            data_message(cast(uint*)_data_in.buffer, length);
            _data_in.post(_data_in.buffer);
        }
        _unfinished = taken == pump_limit;
        while (_events.received(length))
        {
            take_credits(_events.buffer, length);
            auto words = cast(uint*)_events.buffer;
            const payload = volatileLoad(words) >> 16;
            if ((volatileLoad(words) & 0xff) == control_endpoint && length >= 12 && payload >= 4)
                handle(volatileLoad(words + 2) & 0xff_ffff, words + 3, (payload + 8 < length ? payload + 8 : length) - 12);
            _events.post(_events.buffer);
        }
        return true;
    }

    void flush()
    {
        while (_posted != _enqueued && _credits)
        {
            const slot = _posted++ % command_slots;
            auto message = cast(uint*)_memory.outgoing[slot].ptr;
            volatileStore(message + 1, uint(_sequence++) << 8);
            --_credits;
            _commands.send(address(message), _lengths[slot], 0);
        }
    }

    void data_message(uint* message, uint length)
    {
        auto bytes = cast(ubyte*)message;
        const first = volatileLoad(message + 2);
        const peer = volatileLoad(bytes + 10) | volatileLoad(bytes + 11) << 8;
        switch (first & 0xff)
        {
        case 0:
            data_ready = true;
            break;
        case 1:
            if (length >= 60)
                receive(message, length, cast(ushort)peer);
            break;
        case 3:
            if (length >= 18)
            {
                ubyte[6] mac = bytes[12 .. 18];
                _sink.mapped(peer, volatileLoad(bytes + 9), mac[]);
            }
            break;
        case 4:
            _sink.unmapped(peer);
            break;
        case 5:
            _sink.session(first >> 20, first >> 16 & 0xf, first >> 8 & 0xff ? first >> 8 & 0xff : 64);
            break;
        case 6:
            _sink.session(first >> 20, first >> 16 & 0xf, 0);
            break;
        case 7:
            const count = first >> 16 & 0xff;
            foreach (i; 0 .. count)
            {
                if (12 + i * 2 + 2 > length)
                    break;
                finish(volatileLoad(cast(ushort*)(bytes + 12) + i), first >> 8 & 7);
            }
            break;
        case 0xa:
            // One damaged or fragmented frame, which nothing here reassembles.
            if (!receive_frame(null))
                _fault = "receive ring lost its place";
            break;
        case 0xe:
            if (length >= 20)
                finish(volatileLoad(message + 3), volatileLoad(message + 4));
            break;
        default:
            break;
        }
    }

    void finish(uint slot, uint status)
    {
        if (slot >= transmit_slots || !(_transmit_busy[slot / 32] & 1u << slot % 32))
            return;
        _transmit_busy[slot / 32] &= ~(1u << slot % 32);
        --_transmit_used;
        _sink.sent(slot, status);
    }

    enum uint receive_ring = 2048, receive_buffer = 2048;
    enum uint descriptors = 2500, descriptor = 64;
    enum uint queue_peers = 528, queue_tids = 8, queue_state = queue_tids * queue_peers + queue_tids * ((queue_peers + 31) / 32) * 4 + 4;

    bool prepare_data_path()
    {
        ubyte[] take(uint size)
        {
            auto memory = cast(ubyte*)allocate(size);
            return memory ? memory[0 .. size] : null;
        }
        _descriptors = take(descriptors * descriptor);
        _queue_state = take(queue_state);
        // Buffers, then the ring of their addresses, then the index of the next free slot.
        _receive = take(receive_buffers * receive_buffer + receive_ring * 4 + 4);
        _transmit = take(transmit_slots * transmit_size);
        if (!_transmit.ptr || !_descriptors.ptr || !_queue_state.ptr || !_receive.ptr)
            return false;
        auto ring = cast(uint*)(_receive.ptr + receive_buffers * receive_buffer);
        foreach (i; 0 .. receive_buffers)
            volatileStore(ring + i, address(_receive.ptr + i * receive_buffer));
        volatileStore(ring + receive_ring, receive_buffers);
        return true;
    }

    void send_data_setup(uint stage)
    {
        const ring = address(_receive.ptr + receive_buffers * receive_buffer);
        const uint[1] version_request = [0];
        const uint[12] bank = [6 | 8 << 8 | 1 << 16 | descriptor << 24, address(_descriptors.ptr), 0, 0, 0, (descriptors - 1) << 16, 0, 0, 0,
            address(_queue_state.ptr), queue_peers | queue_tids << 16, 1];
        // Word offsets of each part of the hardware receive descriptor, as struct htt_rx_desc_v1 lays them out.
        const uint[10] receive = [2 | 1 << 8, ring + receive_ring * 4, ring, receive_ring | receive_buffer << 16, 0xffff | receive_buffers << 16,
            59 | 75 << 16, 21 | 31 << 16, 3 | 20 << 16, 6 | 10 << 16, 1 | 2 << 16];
        const uint[1] aggregation = [5 | 64 << 8 | 3 << 16];
        const(uint)[] message = stage == 0 ? version_request[] : stage == 1 ? bank[] : stage == 2 ? receive[] : aggregation[];
        auto words = cast(uint*)_memory.data_setup.ptr;
        volatileStore(words, uint(data_endpoint) | cast(uint)message.length * 4 << 16);
        volatileStore(words + 1, uint(_data_sequence++) << 8);
        foreach (i, word; message)
            volatileStore(words + 2 + i, word);
        _data_out.send(address(words), cast(uint)message.length * 4 + 8, 0);
    }

    void take_credits(uint buffer, uint length)
    {
        auto bytes = cast(ubyte*)buffer;
        if (length < 8 || !(volatileLoad(bytes + 1) & 2))
            return;
        const trailer = volatileLoad(bytes + 4);
        const end = 8 + (volatileLoad(cast(uint*)bytes) >> 16);
        if (end > length || trailer > end - 8)
            return;
        for (uint at = end - trailer; at + 4 <= end;)
        {
            const id = volatileLoad(bytes + at), size = volatileLoad(bytes + at + 1);
            at += 4;
            if (at + size > end)
                return;
            for (uint i = at; id == 1 && i + 4 <= at + size; i += 4)
            {
                if (volatileLoad(bytes + i) == control_endpoint)
                    _credits += volatileLoad(bytes + i + 1);
            }
            at += size;
        }
    }

    void handle(uint event, uint* words, uint length)
    {
        if (event == 0x8000)
        {
            service_length = length;
            foreach (i, ref word; service)
                word = i * 4 < length ? volatileLoad(words + i) : 0;
        }
        else if (event == 0x8001)
            firmware_ready = true;
        else if (event == echo_event)
            _echoed |= length >= 4 && volatileLoad(words) == echo_marker;
        else if (step == Step.running)
            _sink.event(event, words[0 .. length / 4]);
    }

    // Peer and descriptor limits follow the Linux driver for firmware that caches peers in host memory.
    bool send_init()
    {
        enum uint interfaces = radio_links, active = 35 + interfaces, peers = 512 + interfaces;
        static immutable uint[42] config = [interfaces, peers, active, 0, 0, 2, active * 2, 32, 3, 3, 100, 100, 100, 40, 2, 4, 3, 3, 8, 0, 0, 0, 1024, 32,
            1, 0, 1, 0, 3, 2500, 2, 16, 0, 0, 0, 0, 0, 1, 0, 0, 1, 0];
        const requests = service[39];
        if (requests > _chunks.length || service_length < 160 + requests * 16)
            return false;
        foreach (i; 0 .. requests)
        {
            const request = service[40 + i * 4 .. 44 + i * 4];
            const units = request[2] & 4 ? active + 1 : request[2] & 2 ? peers + 1 : request[2] & 1 ? interfaces + 1 : request[3];
            const size = units * ((request[1] + 3) & ~3u);
            if (!size || size > 2 * 1024 * 1024)
                return false;
            auto memory = cast(ubyte*)allocate(size);
            if (!memory)
                return false;
            _chunks[_chunk_count++] = HostChunk(request[0], memory[0 .. size]);
        }
        uint[43 + _chunks.length * 3] words;
        words[0 .. 42] = config;
        words[42] = _chunk_count;
        foreach (i, ref chunk; _chunks[0 .. _chunk_count])
        {
            words[43 + i * 3] = chunk.id;
            words[44 + i * 3] = address(chunk.memory.ptr);
            words[45 + i * 3] = cast(uint)chunk.memory.length;
        }
        return command(0xa000, words[0 .. 43 + _chunk_count * 3]);
    }

    // The indication says how many frames are ready, and their buffers come back in ring order.
    void receive(uint* message, uint length, ushort peer)
    {
        const ranges = volatileLoad(message + 3) >> 24;
        const first = 14 + ((volatileLoad(message + 13) & 0xffff) + 3) / 4;
        Received info;
        info.peer = peer;
        info.rssi = above_noise(volatileLoad(cast(ubyte*)message + 16));
        uint count;
        foreach (i; 0 .. ranges)
        {
            if ((first + i + 1) * 4 > length)
                break;
            count += volatileLoad(message + first + i) & 0xff;
        }
        foreach (i; 0 .. count)
        {
            if (!receive_frame(&info))
            {
                _fault = "receive ring lost its place";
                return;
            }
        }
    }

    // Takes one 802.11 frame, which may bundle several packets, each in a buffer of its own.
    bool receive_frame(Received* info)
    {
        auto ring = cast(uint*)(_receive.ptr + receive_buffers * receive_buffer);
        uint head, tail;
        bool whole = info !is null;
        foreach (_; 0 .. receive_buffers)
        {
            const item = volatileLoad(ring + _receive_next);
            auto buffer = cast(uint*)item;
            if (!(volatileLoad(buffer + 1) & 1u << 31))
            {
                recycle(head);
                return false;
            }
            const more = volatileLoad(buffer + 2) >> 16 & 0xff;
            const last = volatileLoad(buffer + 14) >> 15 & 1;
            whole &= !more;
            foreach (i; 0 .. more + 1)
            {
                const next = volatileLoad(ring + _receive_next);
                _receive_next = (_receive_next + 1) % receive_ring;
                ++_held;
                volatileStore(cast(uint*)next + link_word, 0u);
                if (tail)
                    volatileStore(cast(uint*)tail + link_word, next);
                else
                    head = next;
                tail = next;
            }
            if (!last)
                continue;
            if (whole && describe(head, *info))
                _sink.frame(*info, head);
            else
                recycle(head);
            return true;
        }
        recycle(head);
        return false;
    }

    enum uint link_word = 0;
    enum uint undecrypted = 1 << 29 | 1 << 28 | 1 << 27 | 1 << 17 | 1 << 16 | 1 << 13, damaged = 1 << 30, unknown_sender = 1 << 3, not_data = 1 << 9 | 1 << 8 | 1 << 7;

    static uint padding(uint* buffer)
        => volatileLoad(buffer + 18) >> 10 & 7;

    void post_receive(uint item)
    {
        auto ring = cast(uint*)(_receive.ptr + receive_buffers * receive_buffer);
        const slot = volatileLoad(ring + receive_ring);
        volatileStore(cast(uint*)item + 1, 0u);
        volatileStore(ring + slot, item);
        barrier();
        volatileStore(ring + receive_ring, (slot + 1) % receive_ring);
        --_held;
    }

    void send_control(scope const(uint)[] payload)
    {
        auto words = cast(uint*)_memory.message.ptr;
        volatileStore(words, cast(uint)payload.length * 4 << 16);
        volatileStore(words + 1, 0u);
        foreach (i, word; payload)
            volatileStore(words + 2 + i, word);
        _command.send(address(words), cast(uint)payload.length * 4 + 8, 0);
    }

    uint connect(const ref GenericTimer timer, uint service_id, uint flags, ref ubyte endpoint, Step following)
    {
        if (!_deadline)
        {
            const uint[2] request = [2 | service_id << 16, flags];
            send_control(request);
            expire(timer, 1000);
        }
        uint length;
        if (!_command.sent() || !_response.received(length))
            return wait(timer, "service did not connect", 5);
        auto words = cast(uint*)_response.buffer;
        const first = volatileLoad(words + 2), second = volatileLoad(words + 3);
        _response.post(_response.buffer);
        if (length < 16 || first != (3 | service_id << 16) || (second & 0xff))
            return fail("service was refused");
        endpoint = second >> 8 & 0xff;
        return next(following);
    }

    bool prepare(ref RadioImages images)
    {
        RadioFirmware firmware;
        SwapSegment segment;
        if (!parse_firmware(images.firmware, firmware))
            return false;
        if (firmware.swap.length)
        {
            _swap = (cast(ubyte*)allocate(firmware.swap.length))[0 .. firmware.swap.length];
            if (!_swap.ptr || !unpack_swap(firmware.swap, _swap, address(_swap.ptr), segment))
                return false;
        }
        _address = images.calibration[6 .. 12];
        return loader.start(firmware, images.calibration, images.board, segment);
    }

    void free_memory()
    {
        if (_swap.ptr)
            release(_swap);
        _swap = null;
        foreach (ref chunk; _chunks[0 .. _chunk_count])
            release(chunk.memory);
        _chunk_count = 0;
        if (_descriptors.ptr)
            release(_descriptors);
        if (_queue_state.ptr)
            release(_queue_state);
        if (_receive.ptr)
            release(_receive);
        if (_transmit.ptr)
            release(_transmit);
        _descriptors = _queue_state = _receive = _transmit = null;
        release((cast(ubyte*)_memory)[0 .. Memory.sizeof]);
        _memory = null;
    }

    uint gcc_block() const
        => gcc + 0x1_f000 + _radio * 0x1000;
    uint radio_base() const
        => 0x0a00_0000 + _radio * 0x80_0000;
    uint halt_request() const
        => tcsr + 0x5_2000 + _radio * 0x10;
    uint ce(uint pipe) const
        => radio_base + 0x4_a000 + pipe * 0x400;

    uint next(Step value)
    {
        step = value;
        _deadline = 0;
        _index = 0;
        return 1;
    }

    uint fail(string message)
    {
        if (_failed || _stopping)
        {
            // The radio may still own its DMA memory, so leave it allocated.
            if (!error)
                error = message;
            step = Step.failed;
            return 0;
        }
        error = message;
        _failed = true;
        // Nothing has been handed to the radio before its core answers.
        if (step == Step.clocks)
        {
            free_memory();
            step = Step.failed;
            return 0;
        }
        return next(Step.stop);
    }

    void expire(const ref GenericTimer timer, uint milliseconds)
    {
        _deadline = timer.read() + timer.ticks_at(milliseconds * 1_000_000UL);
    }

    uint wait(const ref GenericTimer timer, string message, uint delay = 1)
        => timer.read() < _deadline ? delay : fail(message);

    void mask_interrupts()
    {
        // Touching the registers of a radio without a clock hangs the CPU beyond the watchdog's reach.
        if (!clocked)
            return;
        write(radio_base + interrupt_enable, 0);
        write(radio_base + interrupt_clear, interrupt_sources);
        read(radio_base + interrupt_enable);
    }

    // One transfer a turn, each acting on what the one before it read.
    uint configure_target(const ref GenericTimer timer)
    {
        enum problem = "target configuration failed";
        uint value;
        if (_index)
        {
            uint length;
            if (!_diag.sent() || !_diag.received(length))
                return wait(timer, problem);
            value = volatileLoad(&_memory.diag[0]);
            const bool pointer = _index == 1 || _index == 2 || _index == 4;
            if (length != _diag_length || pointer && !value)
                return fail(problem);
        }
        switch (_index++)
        {
        case 0:
            diag_read(host_interest + hi_interconnect_state);
            break;
        case 1:
            _interconnect = value;
            diag_read(value);
            break;
        case 2:
            diag_write(value, cast(const(uint)[])target_pipes[]);
            break;
        case 3:
            diag_read(_interconnect + 4);
            break;
        case 4:
            diag_write(value, cast(const(uint)[])service_pipes[]);
            break;
        case 5:
            diag_read(_interconnect + 32);
            break;
        case 6:
            // Clear the PCIe L1 flag.
            diag_write(_interconnect + 32, value & ~1u);
            break;
        case 7:
            diag_read(host_interest + hi_early_alloc);
            break;
        case 8:
            // Early allocation gives the first RAM bank to code.
            diag_write(host_interest + hi_early_alloc, value | 0x6d8a_0001);
            break;
        case 9:
            diag_read(host_interest + hi_option_flag2);
            break;
        case 10:
            diag_write(host_interest + hi_option_flag2, value | 0x10);
            break;
        default:
            set(radio_base + 0x8_2000, 1);
            return next(Step.request);
        }
        expire(timer, 10);
        return 1;
    }

    // The diagnostic pipe addresses internal SRAM directly and maps everything else above 1 MiB.
    uint target_address(uint value) const
    {
        const region = value & 0xf_ffff;
        return read(radio_base + 0x4_0030) | region | (region >= 0xc_0000 ? 0 : 0x10_0000);
    }

    void diag_read(uint source)
    {
        _diag_length = 4;
        _diag.post(address(_memory.diag.ptr));
        _diag.send(target_address(source), _diag_length, 0);
    }

    void diag_write(uint destination, uint value)
    {
        diag_write(destination, (&value)[0 .. 1]);
    }

    void diag_write(uint destination, scope const(uint)[] data)
    {
        foreach (i, word; data)
            volatileStore(&_memory.diag[i], word);
        _diag_length = cast(uint)data.length * 4;
        _diag.post(target_address(destination));
        _diag.send(address(_memory.diag.ptr), _diag_length, 0);
    }
}

private:

enum uint ce_host_interrupts = 0x2c;
enum uint command_slots = 128, command_size = 1024;
enum uint pump_limit = 64;
enum uint transmit_slots = 512, transmit_size = 2048, transmit_offset = 96;
enum uint events_waiting = 32, messages_waiting = 256;

__gshared ubyte[2048] _bounce;

struct Descriptor
{
    uint address;
    ushort length;
    ushort flags;
}

struct HostChunk
{
    uint id;
    ubyte[] memory;
}

struct Memory
{
    Descriptor[8] command_ring, response_ring, diag_source, diag_destination;
    uint[8] words;
    uint[128] diag;
    align(4) ubyte[max_message] message;
    align(4) ubyte[2048][4] control;
    align(8) Descriptor[events_waiting] event_ring;
    align(4) ubyte[2048][events_waiting - 1] events;
    align(8) Descriptor[command_slots] outgoing_ring;
    align(4) ubyte[command_size][command_slots] outgoing;
    align(8) Descriptor[transmit_slots * 2] data_out_ring;
    align(8) Descriptor[messages_waiting] data_in_ring;
    align(4) ubyte[256] data_setup;
    align(4) ubyte[512][4 * radio_links] beacons;
    align(4) ubyte[512][messages_waiting - 1] data_in;
}

// Every ring length is a power of two.
struct Pipe
{
    nothrow @nogc:

    uint buffer, entries;

    void init_source(uint registers, Descriptor[] ring, uint largest)
    {
        _registers = registers;
        _source = ring.ptr;
        entries = cast(uint)ring.length;
        _source_write = read(registers + 0x3c) & (entries - 1);
        write(registers + 0x00, address(ring.ptr));
        write(registers + 0x04, entries);
        write(registers + 0x10, (read(registers + 0x10) & ~0x1_ffffu) | largest);
        write(registers + 0x4c, entries);
    }

    void init_destination(uint registers, Descriptor[] ring)
    {
        _registers = registers;
        _destination = ring.ptr;
        _destination_mask = cast(uint)ring.length - 1;
        _destination_done = read(registers + 0x48) & _destination_mask;
        _destination_write = read(registers + 0x40) & _destination_mask;
        write(registers + 0x08, address(ring.ptr));
        write(registers + 0x0c, cast(uint)ring.length);
        clear(registers + 0x10, 1 << 17);
        write(registers + 0x50, cast(uint)ring.length);
    }

    void send(uint buffer, uint length, uint id)
    {
        store(_source[_source_write], buffer, length | (id & 0xfff) << 20);
        _source_write = (_source_write + 1) & (entries - 1);
        barrier();
        write(_registers + 0x3c, _source_write);
    }

    void post(uint buffer)
    {
        store(_destination[_destination_write], buffer, 0);
        _destination_write = (_destination_write + 1) & _destination_mask;
        barrier();
        write(_registers + 0x40, _destination_write);
    }

    uint pending() const
        => (_source_write - read(_registers + 0x44)) & (entries - 1);
    bool sent() const
        => !pending();

    bool received(out uint length)
    {
        length = volatileLoad(cast(uint*)&_destination[_destination_done].length) & 0xffff;
        if (!length)
            return false;
        barrier();
        buffer = volatileLoad(&_destination[_destination_done].address);
        _destination_done = (_destination_done + 1) & _destination_mask;
        return true;
    }

private:
    Descriptor* _source, _destination;
    uint _registers, _source_write, _destination_write, _destination_done, _destination_mask;

    static void store(ref Descriptor entry, uint buffer, uint control)
    {
        volatileStore(&entry.address, buffer);
        volatileStore(cast(uint*)&entry.length, control);
    }
}

struct TargetPipe
{
    uint pipe, direction, entries, largest, flags, reserved;
}

struct ServicePipe
{
    uint service, direction, pipe;
}

enum uint to_host = 1, to_target = 2, both_ways = 3;
enum uint no_interrupt = 1 << 3;

static immutable TargetPipe[10] target_pipes = [
    TargetPipe(0, to_target, 32, 256),
    TargetPipe(1, to_host, 32, 2048),
    TargetPipe(2, to_host, 64, 2048),
    TargetPipe(3, to_target, 32, 2048),
    TargetPipe(4, to_target, 256, 256),
    TargetPipe(5, to_host, 32, 512),
    TargetPipe(6, both_ways, 32, 4096),
    TargetPipe(7, both_ways, 0, 0),
    TargetPipe(8, to_host, 64, 2048, no_interrupt),
    TargetPipe(9, both_ways, 32, 2048, no_interrupt),
];

static immutable ServicePipe[17] service_pipes = [
    ServicePipe(0x104, to_target, 3), ServicePipe(0x104, to_host, 2),
    ServicePipe(0x102, to_target, 3), ServicePipe(0x102, to_host, 2),
    ServicePipe(0x101, to_target, 3), ServicePipe(0x101, to_host, 2),
    ServicePipe(0x103, to_target, 3), ServicePipe(0x103, to_host, 2),
    ServicePipe(0x100, to_target, 3), ServicePipe(0x100, to_host, 2),
    ServicePipe(0x001, to_target, 0), ServicePipe(0x001, to_host, 1),
    ServicePipe(0xfe00, to_target, 0), ServicePipe(0xfe00, to_host, 1),
    ServicePipe(0x300, to_target, 4), ServicePipe(0x300, to_host, 5),
    ServicePipe(0, 0, 0),
];

static assert(target_pipes.sizeof <= Memory.diag.sizeof && service_pipes.sizeof <= Memory.diag.sizeof);

void* allocate(size_t size)
{
    import urt.mem.alloc : alloc_zeroed, MemFlags;
    return alloc_zeroed(size, 64, MemFlags.dma).ptr;
}

void release(ubyte[] memory)
{
    import urt.mem.alloc : free;
    free(cast(void[])memory);
}

uint address(const void* pointer)
    => cast(uint)pointer;

uint read(uint register)
    => volatileLoad(cast(uint*)register);

void write(uint register, uint value)
{
    volatileStore(cast(uint*)register, value);
}

void set(uint register, uint bits)
    => write(register, read(register) | bits);
void clear(uint register, uint bits)
    => write(register, read(register) & ~bits);
