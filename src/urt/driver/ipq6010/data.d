// Carries frames between the rings and both radios, per Linux's ath11k dp_rx.c and dp_tx.c.
module urt.driver.ipq6010.data;

import urt.driver.ipq6010.frames;
import urt.driver.ipq6010.queues;
import urt.driver.ipq6010.ring;
import urt.driver.ipq6010.rxdma;
import urt.driver.ipq6010.umac;
import urt.driver.qualcomm.dma : dma_prepare_tx;
import urt.driver.wifi_radio : Received;
import urt.mem.alloc : alloc, free, MemFlags;

import core.volatile : volatileLoad;

nothrow @nogc:

// ---- receiving ----

__gshared ReceiveMemory[2] receive_memory;
__gshared RetiredQueues retired_queues;

// A received frame is named by its first buffer, and each buffer by its radio and number.
enum uint no_item = uint.max;

uint item_radio(uint item)
    => item >> 18 & 1;

// How many buffers the radio has left.
uint receive_room(uint radio)
    => ReceiveMemory.entries - _held[radio];

// Sorts the frames that have arrived by radio. Returns true if more wait than one turn takes.
bool sort_received()
{
    enum uint turn = 256;
    auto ring = &umac_rings[UmacRing.received];
    uint taken;
    for (; taken < turn && ring.waiting; ++taken)
    {
        const entry = ReceivedEntry(ring.entry);
        ring.advance();
        auto memory = buffer(entry.cookie);
        if (!memory)
            continue;
        ++_held[item_radio(entry.cookie)];
        memory[Link.buffer] = no_item;
        *(_last ? _last + Link.buffer : &_first) = entry.cookie;
        _last = memory;
        // A packet that needs several buffers is longer than any network here allows.
        _spoilt |= !entry.good || entry.more;
        if (!entry.last)
            continue;
        if (_spoilt)
            recycle_item(_first);
        else
        {
            auto frame = buffer_start(_first);
            auto queue = &_arrived[item_radio(_first)];
            frame[Link.frame] = no_item;
            frame[Link.peer] = entry.peer;
            *(queue.last ? queue.last + Link.frame : &queue.first) = _first;
            queue.last = frame;
        }
        _last = null;
        _spoilt = false;
    }
    if (taken)
        ring.publish();

    take_refused(umac_rings[UmacRing.refused]);
    foreach (ref memory; receive_memory)
    {
        if (memory.started)
            take_refused(memory.errors);
    }
    auto discarded = &umac_rings[UmacRing.discarded];
    while (discarded.waiting)
    {
        enum uint kind = 7 << 6;
        const entry = discarded.entry;
        if (!(entry[2] & kind))
            recycle_buffer(entry[1] >> 11);
        discarded.advance();
        discarded.publish();
    }
    auto status = &umac_rings[UmacRing.queue_status];
    while (status.waiting)
    {
        status.advance();
        status.publish();
        retired_queues.finished();
    }
    retired_queues.send(umac_rings[UmacRing.queue_command]);
    publish_buffers();
    return taken == turn;
}

bool has_received(uint radio)
    => _arrived[radio].last !is null;

// The next frame for this radio, or no_item.
uint next_received(uint radio, out ushort peer)
{
    auto queue = &_arrived[radio];
    if (!queue.last)
        return no_item;
    const item = queue.first;
    auto frame = buffer_start(item);
    peer = cast(ushort)frame[Link.peer];
    queue.first = frame[Link.frame];
    if (queue.first == no_item)
        queue.last = null;
    return item;
}

// The radios see the buffers that come back after this.
void publish_buffers()
{
    foreach (ref memory; receive_memory)
    {
        if (memory.started)
            memory.publish();
    }
}

bool describe_item(uint item, ref Received info)
{
    const first = header(item);
    uint last = item;
    for (uint at = item; at != no_item; at = buffer_start(at)[Link.buffer])
        last = at;
    info.rssi = above_noise(packet_level(first));
    return describe_received(first, header(last), info);
}

void item_header(uint item, ref ubyte[32] dst)
{
    dst = original_header(header(item))[0 .. 32];
}

void unpack_item(uint item, scope void delegate(const(ubyte)[] packet) nothrow @nogc take)
{
    for (uint at = item; at != no_item; at = buffer_start(at)[Link.buffer])
    {
        enum size_t start = receive_header * 4;
        const head = header(at);
        const raw = packet_format(head) == 0, length = packet_length(head), padding = raw ? 0 : packet_padding(head);
        // A raw frame still ends in its checksum.
        const wanted = !raw ? length : length > 4 ? length - 4 : 0;
        if (wanted >= 10 && start + padding + wanted <= receive_buffer_size)
            take((cast(const(ubyte)*)head.ptr)[start + padding .. start + padding + wanted]);
    }
    recycle_item(item);
    publish_buffers();
}

void recycle_item(uint item)
{
    while (item != no_item)
    {
        const next = buffer_start(item)[Link.buffer];
        --_held[item_radio(item)];
        recycle_buffer(item);
        item = next;
    }
}

// The radio hears nothing below this, in dBm, and measures upwards from here.
byte above_noise(uint level) pure
    => cast(byte)(-95 + (level < 95 ? level : 95));


// ---- sending ----

enum uint send_slots = 512;

// The slots of both radios share one number space.
uint slot_radio(uint slot)
    => slot / send_slots;

// A copy of each frame on its way, for one radio.
struct SendMemory
{
nothrow @nogc:

    uint used;

    @disable this(this);

    ~this()
    {
        free(_memory);
    }

    bool start()
    {
        _busy[] = _done[] = _failed[] = 0;
        used = _next = 0;
        if (!_memory.ptr)
            _memory = cast(ubyte[])alloc(send_slots * slot_size, 64);
        return _memory.ptr !is null;
    }

    // Copies the frame. Returns its slot, or a negative number. The last few slots are for `urgent` frames, so a full queue cannot hold up a join.
    int put(scope const(ubyte)[] frame, bool urgent, out uint memory)
    {
        enum uint reserved = 16;
        if (frame.length > slot_size || used >= (urgent ? send_slots : send_slots - reserved))
            return -1;
        while (_busy[_next / 32] & 1u << _next % 32)
            _next = (_next + 1) % send_slots;
        const slot = _next;
        _next = (_next + 1) % send_slots;
        _busy[slot / 32] |= 1u << slot % 32;
        ++used;
        auto copy = _memory[slot * slot_size .. slot * slot_size + frame.length];
        copy[] = frame[];
        dma_prepare_tx(copy.ptr, copy.length);
        memory = address(copy.ptr);
        return slot;
    }

    // The hardware is done with the slot, which stays taken until next_sent() returns it.
    void finish(uint slot, bool acknowledged)
    {
        slot %= send_slots;
        const bit = 1u << slot % 32;
        _done[slot / 32] |= _busy[slot / 32] & bit;
        if (!acknowledged)
            _failed[slot / 32] |= bit;
    }

    bool has_sent() const
    {
        uint any;
        foreach (done; _done)
            any |= done;
        return any != 0;
    }

    // Frees a slot whose frame is finished and returns it, or a negative number.
    int next_sent(out bool acknowledged)
    {
        foreach (uint i, ref done; _done)
        {
            if (!done)
                continue;
            uint n;
            while (!(done >> n & 1))
                ++n;
            const bit = 1u << n;
            acknowledged = !(_failed[i] & bit);
            done &= ~bit;
            _failed[i] &= ~bit;
            _busy[i] &= ~bit;
            --used;
            return i * 32 + n;
        }
        return -1;
    }


private:

    enum size_t slot_size = 1664;

    ubyte[] _memory;
    uint[send_slots / 32] _busy, _done, _failed;
    uint _next;
}

bool send_room()
    => umac_rings[UmacRing.send].room;

void send_frame(ref const SendOrder order)
{
    auto ring = &umac_rings[UmacRing.send];
    order_send(ring.entry, order);
    ring.advance();
    ring.publish();
}

void sort_sent(ref SendMemory[2] memory)
{
    auto ring = &umac_rings[UmacRing.sent];
    while (ring.waiting)
    {
        bool acknowledged;
        const slot = sent_slot(ring.entry, acknowledged);
        ring.advance();
        ring.publish();
        if (slot_radio(slot) < memory.length)
            memory[slot_radio(slot)].finish(slot, acknowledged);
    }
}

// Call it once the processor is off, before it starts again.
void forget_frames()
{
    _held[] = 0;
    _arrived[] = Arrived.init;
    _last = null;
    _spoilt = false;
    retired_queues.clear();
}


private:

// Words at the start of a buffer, which nothing else here reads: its next buffer, and in the first also the next frame and the sender.
enum Link : uint { buffer, frame, peer }

struct Arrived
{
    uint first;
    uint* last;
}

__gshared uint[2] _held;
__gshared Arrived[2] _arrived;

// The frame whose buffers are still arriving.
__gshared uint _first;
__gshared uint* _last;
__gshared bool _spoilt;

uint* buffer_start(uint item)
    => receive_memory[item_radio(item)].start_of(item);

const(uint)[] header(uint item)
    => buffer_start(item)[0 .. receive_header];

uint* buffer(uint cookie)
    => cast(uint*)receive_memory[item_radio(cookie)].buffer(cookie).ptr;

void recycle_buffer(uint cookie)
{
    auto memory = &receive_memory[item_radio(cookie)];
    if (memory.started)
        memory.recycle(cookie);
}

// The hardware lists the buffers of each of these frames in a block of its own, which goes back to it.
void take_refused(ref Ring ring)
{
    auto release = &umac_rings[UmacRing.release];
    bool any;
    while (ring.waiting && release.room)
    {
        const entry = ring.entry;
        if (auto links = link_block(entry[0]))
        {
            foreach (i; 0 .. 6)
            {
                auto at = links + 8 + i * 4;
                if (!volatileLoad(at))
                    break;
                recycle_buffer(volatileLoad(at + 1) >> 11);
            }
            enum uint by_us = 4, link_list = 1 << 6;
            auto back = release.entry;
            back[0] = entry[0];
            back[1] = entry[1];
            back[2] = link_list | by_us;
            back[3 .. 8] = 0;
            release.advance();
        }
        ring.advance();
        any = true;
    }
    if (!any)
        return;
    release.publish();
    ring.publish();
}
