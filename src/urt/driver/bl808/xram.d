// BL808 frame channels: a ring per channel and direction in the cores' shared XRAM, each frame built in place
// and announced as {position, length} through the mailbox. Frames carry no header; a channel carries one kind.
// Each open takes a new number. An end tells the peer its state, {its number, the peer's number as it last heard
// it, its cursor}, when it opens, closes, or hears a new number. The link is up once the peer names this end's
// number: only what it posts after that is for this open, and all up to that cursor is dropped. The mailbox keeps
// states and announcements in order.
// These messages carry no version: both cores must be updated together.
module urt.driver.bl808.xram;

import core.volatile : volatileLoad, volatileStore;

import urt.atomic;
import urt.driver.bl808.ipc;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint xram_channels = 1;
enum uint xram_frames_in_flight = 32;

// Runs in the doorbell interrupt when frames arrive or the peer releases room.
alias XramNotify = void function(uint channel) nothrow @nogc;

// The largest frame a channel carries: a quarter ring, so three are in flight even across a wrap.
size_t xram_mtu()
    => (ring_capacity / 4) & ~7u;

bool xram_open(uint channel, ubyte frame_id, ubyte space_id, XramNotify notify)
{
    if (channel >= xram_channels)
        return false;
    Channel* c = &g_channels[channel];
    ipc_handle(frame_id, &on_frame);
    ipc_handle(space_id, &on_space);
    ipc_on_space(&on_mailbox_space);

    auto guard = irq_critical();
    Ring tx = Ring(tx_ring(channel));
    c.sent = tx.load(produced);
    c.requested = tx.load(space_requested);
    // odd, so never the 0 of a closed end
    c.number = (tx.load(open_number) | 1) + 2;
    tx.store(open_number, c.number);
    c.peer = 0;
    c.linked = c.matched = c.answering = false;
    c.frame_id = frame_id;
    c.space_id = space_id;
    c.notify = notify;
    tell(c);
    return true;
}

void xram_close(uint channel)
{
    if (channel >= xram_channels)
        return;
    Channel* c = &g_channels[channel];
    auto guard = irq_critical();
    c.number = c.peer = 0;
    c.linked = c.matched = c.answering = false;
    c.notify = null;
    tell(c);
}

// The peer's session: 0 while the link is down, and a new number each time either end reopens. The frames of
// earlier sessions are dropped here, so call this before receiving.
uint xram_link(uint channel)
{
    if (channel >= xram_channels)
        return 0;
    Channel* c = &g_channels[channel];
    auto guard = irq_critical();
    if (c.answering)
    {
        c.answering = false;
        tell(c);
    }
    if (c.matched && !c.linked)
    {
        c.linked = true;
        if (++c.epoch == 0)
            c.epoch = 1;
        c.rx_tail = c.session_head;
        release_to(channel, c.session_start);
    }
    return c.linked ? c.epoch : 0;
}

// Room for two frames of the channel's MTU and a few spare frames: a producer that waits for this leaves room
// for any frame that cannot wait. When there is none, notify runs once the peer releases some.
bool xram_writable(uint channel)
{
    uint start;
    return channel < xram_channels && fits(channel, 2 * xram_mtu(), spare_frames, start);
}

// A frame of up to max_length bytes, 8-aligned in XRAM, to build in place; null when the ring has no room,
// and notify runs once the peer releases some. One reservation at a time per channel.
void[] xram_reserve(uint channel, size_t max_length)
{
    uint start;
    if (channel >= xram_channels || max_length == 0 || max_length > xram_mtu() || !fits(channel, max_length, 0, start))
        return null;
    Channel* c = &g_channels[channel];
    c.start = start;
    c.reserved = cast(uint)max_length;
    c.reserving = true;
    return Ring(tx_ring(channel)).data[offset_of(start) .. offset_of(start) + max_length];
}

// Announces the reserved frame, trimmed to length.
bool xram_post(uint channel, size_t length)
{
    if (channel >= xram_channels)
        return false;
    Channel* c = &g_channels[channel];
    if (!c.reserving || length == 0 || length > c.reserved)
        return false;
    Ring tx = Ring(tx_ring(channel));
    ipc_shared_clean(tx.data[offset_of(c.start) .. offset_of(c.start) + length]);
    c.sent = cursor(frames_of(c.sent) + 1, advance(c.start, round8(length)));
    tx.store(produced, c.sent);

    auto guard = irq_critical();
    c.reserving = false;
    c.announce = [c.start, cast(uint)length];
    c.unannounced = !ipc_send(c.frame_id, c.announce[]);
    return true;
}

void xram_abandon(uint channel)
{
    if (channel < xram_channels)
        g_channels[channel].reserving = false;
}

// The next frame, read in place and valid until xram_release; null when none has arrived.
const(void)[] xram_receive(uint channel)
{
    if (channel >= xram_channels)
        return null;
    Channel* c = &g_channels[channel];
    // in this order, or an interrupt between the two could offer the next session's frame
    immutable uint head = atomicLoad(c.rx_head);
    if (!c.linked || c.rx_tail == head)
        return null;
    immutable uint[2] entry = c.rx_queue[c.rx_tail % xram_frames_in_flight];
    immutable uint offset = offset_of(entry[0]);
    if (offset + entry[1] > ring_capacity)
        return null;
    const(ubyte)[] frame = Ring(rx_ring(channel)).data[offset .. offset + entry[1]];
    ipc_shared_invalidate(frame);
    return frame;
}

void xram_release(uint channel)
{
    if (channel >= xram_channels)
        return;
    Channel* c = &g_channels[channel];
    if (c.rx_tail == atomicLoad(c.rx_head))
        return;
    immutable uint[2] entry = c.rx_queue[c.rx_tail % xram_frames_in_flight];
    ++c.rx_tail;
    release_to(channel, cursor(frames_of(c.released) + 1, advance(entry[0], round8(entry[1]))));
}


private:

// Each ring: the sender's words on one cache line, the receiver's on the next, then the frames. Each side's
// cursor is one word, its frame count over its position, so the peer reads both at once. Positions run modulo
// twice the capacity, so a wrap never breaks the offset sequence and a full ring is told from an empty one. A
// sender out of room bumps its request; the receiver signals space until it has answered the latest. Each side
// keeps its own words in RAM and only writes them through, so an interrupt never invalidates a store D0 has
// yet to clean. The open number outlives a restart of D0, so nothing still in the
// mailbox names it; M0 clears it only with the mailbox.
enum size_t cache_line = 64;
enum uint produced = 0, space_requested = 4, open_number = 8, consumed = cache_line;
enum uint spare_frames = 4;
enum size_t ring_header = 2 * cache_line;
enum uint ring_stride = cast(uint)((ipc_shared_size / (xram_channels * 2)) & ~(cache_line - 1));
enum uint ring_capacity = cast(uint)(ring_stride - ring_header);

static assert(2 * ring_capacity <= ushort.max + 1);

struct Channel
{
    XramNotify notify;
    uint start;
    uint reserved;
    uint sent;
    uint requested;
    uint released;
    uint answered;
    uint epoch;
    uint[2] announce;
    uint[2][xram_frames_in_flight] rx_queue;
    shared uint rx_head;
    uint rx_tail;
    uint number, peer;
    uint session_head, session_start;
    ubyte frame_id, space_id;
    bool reserving, unannounced, untold, answering, matched, linked;
}

__gshared Channel[xram_channels] g_channels;

// Ring 2c carries M0 to D0 on channel c, ring 2c + 1 D0 to M0.
version (BL808_M0)
{
    uint tx_ring(uint channel) => channel * 2;
    uint rx_ring(uint channel) => channel * 2 + 1;
}
else
{
    uint tx_ring(uint channel) => channel * 2 + 1;
    uint rx_ring(uint channel) => channel * 2;
}

enum uint span = 2 * ring_capacity;

uint round8(size_t length) pure
    => cast(uint)(length + 7) & ~7u;

uint advance(uint position, uint length) pure
{
    immutable uint p = position + length;
    return p >= span ? p - span : p;
}

uint distance(uint from, uint to) pure
    => to >= from ? to - from : to + span - from;

uint offset_of(uint position) pure
    => position >= ring_capacity ? position - ring_capacity : position;

uint cursor(uint frames, uint position) pure
    => frames << 16 | position;

uint frames_of(uint cursor) pure
    => cursor >> 16;

uint position_of(uint cursor) pure
    => cursor & 0xFFFF;

// The request goes up before the second look, and the receiver looks at it after releasing room, so one of
// the two sees the other.
bool fits(uint channel, size_t length, uint spare, out uint start)
{
    Channel* c = &g_channels[channel];
    if (!c.linked || c.untold || c.reserving || c.unannounced)
        return false;
    Ring tx = Ring(tx_ring(channel));
    if (room(c, tx, length, spare, start))
        return true;
    tx.store(space_requested, ++c.requested);
    return room(c, tx, length, spare, start);
}

// The position a frame of length starts at, past any skip to the ring's start, if it fits.
bool room(Channel* c, ref Ring tx, size_t length, uint spare, out uint start)
{
    immutable uint freed = tx.load(consumed);
    if (((frames_of(c.sent) - frames_of(freed)) & 0xFFFF) + spare >= xram_frames_in_flight)
        return false;
    immutable uint head = position_of(c.sent), size = round8(length);
    immutable uint at = offset_of(head);
    immutable uint skip = ring_capacity - at < size ? ring_capacity - at : 0;
    start = advance(head, skip);
    return ring_capacity - distance(position_of(freed), head) >= skip + size;
}

Channel* channel_of(ubyte id, bool frame)
{
    foreach (ref c; g_channels)
        if (c.notify !is null && (frame ? c.frame_id : c.space_id) == id)
            return &c;
    return null;
}

// Gives the peer back its room up to the cursor, and tells it if it waits on some.
void release_to(uint channel, uint released)
{
    g_channels[channel].released = released;
    Ring(rx_ring(channel)).store(consumed, released);
    signal_space(channel);
}

// Tells a sender waiting on room that it has some; a full mailbox leaves it to on_mailbox_space.
void signal_space(uint channel)
{
    Channel* c = &g_channels[channel];
    immutable uint request = Ring(rx_ring(channel)).load(space_requested);
    if (request != c.answered && ipc_send(c.space_id, null))
        c.answered = request;
}

// Under irq_critical. Ends the session before it here: the state's cursor covers a frame not yet announced. A
// full mailbox leaves the state, as it then stands, to on_mailbox_space.
void tell(Channel* c)
{
    c.reserving = c.unannounced = false;
    c.untold = !send_state(c);
}

bool send_state(Channel* c)
{
    uint[3] state = [c.number, c.peer, c.sent];
    return ipc_send(c.frame_id, state[]);
}

void on_frame(ubyte id, const(void)[] payload)
{
    Channel* c = channel_of(id, true);
    if (c is null)
        return;
    immutable uint head = atomicLoad(c.rx_head);
    if (payload.length == 3 * uint.sizeof)
    {
        const(uint)* state = cast(const(uint)*)payload.ptr;
        if (state[0] != c.peer)
        {
            c.peer = state[0];
            c.answering = c.peer != 0;
            c.linked = c.matched = false;
        }
        if (state[1] == c.number && !c.matched)
        {
            c.matched = true;
            c.session_head = head;
            c.session_start = state[2];
        }
    }
    else
    {
        if (payload.length != 2 * uint.sizeof || !c.matched)
            return;
        immutable uint[2] entry = *cast(const(uint[2])*)payload.ptr;
        if (entry[0] >= span || entry[1] > ring_capacity || head - c.rx_tail >= xram_frames_in_flight)
            return;
        c.rx_queue[head % xram_frames_in_flight] = entry;
        atomicStore(c.rx_head, head + 1);
    }
    c.notify(cast(uint)(c - g_channels.ptr));
}

void on_space(ubyte id, const(void)[])
{
    if (Channel* c = channel_of(id, false))
        c.notify(cast(uint)(c - g_channels.ptr));
}

void on_mailbox_space()
{
    foreach (i, ref c; g_channels)
    {
        if (c.notify)
            signal_space(cast(uint)i);
        if (c.untold)
            c.untold = !send_state(&c);
        else if (c.unannounced)
            c.unannounced = !ipc_send(c.frame_id, c.announce[]);
        else
            continue;
        if (c.notify && !c.untold && !c.unannounced)
            c.notify(cast(uint)i);
    }
}

struct Ring
{
nothrow @nogc:
    ubyte* base;

    this(uint index)
    {
        base = cast(ubyte*)ipc_shared().ptr + index * ring_stride;
    }

    ubyte[] data()
        => (base + ring_header)[0 .. ring_capacity];

    uint load(uint offset)
    {
        uint* p = cast(uint*)(base + offset);
        ipc_shared_invalidate(p[0 .. 1]);
        immutable uint v = volatileLoad(p);
        atomic_fence();
        return v;
    }

    void store(uint offset, uint value)
    {
        uint* p = cast(uint*)(base + offset);
        atomic_fence();
        volatileStore(p, value);
        ipc_shared_clean(p[0 .. 1]);
        atomic_fence();
    }
}
