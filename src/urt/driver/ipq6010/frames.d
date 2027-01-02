// What the radio hardware reads and writes beside each frame, per Linux's ath11k hal_desc.h, rx_desc.h and hal_rx.c.
module urt.driver.ipq6010.frames;

import urt.driver.wifi_radio : Encapsulation, no_tid, Received;

nothrow @nogc:

// ---- receiving ----

// The hardware puts this many words before each received packet, and up to three bytes of padding after them.
enum size_t receive_header = 96;

// One entry of the ring of received packets.
struct ReceivedEntry
{
nothrow @nogc:

    uint cookie;            // names the buffer
    ushort peer;
    bool good, first, last, more;

    this(const(uint)* entry)
    {
        enum uint wanted = 1;
        cookie = entry[1] >> 11;
        peer = cast(ushort)entry[3];
        const flags = entry[4];
        first = (flags & 1) != 0;
        last = (flags & 2) != 0;
        more = (flags & 4) != 0;
        good = (entry[7] >> 9 & 3) == wanted;
    }
}

// Describes a frame from the headers of its first and last packets. False if it should be dropped.
bool describe_received(scope const(uint)[] first, scope const(uint)[] last, ref Received info)
{
    enum uint damaged = 1u << 31 | 1 << 28 | 1 << 27 | 1 << 17 | 1 << 16, undecrypted = 1 << 30 | 1 << 29, not_data = 1 << 9 | 1 << 8 | 1 << 7;
    enum uint group = 1 << 2, unknown_sender = 1 << 3, no_class = 1 << 6, finished = 1u << 31;
    const flags = first[20] | last[20];
    info.raw = packet_format(first) == 0;
    info.group = (flags & group) != 0;
    // What a sender the radio does not know sends comes as it was on the air.
    info.stranger = info.raw && flags & unknown_sender;
    if (flags & damaged || !(last[21] & finished) || !info.raw && flags & (undecrypted | not_data))
        return false;
    info.retry = (first[35] >> 19 & 1) != 0;
    info.sequence = first[35] >> 20;
    info.encryption = first[36] >> 2 & 0xf;
    info.packet_number = first[37] | ulong(first[38] & 0xffff) << 32;
    const tid = first[36] >> 14 & 0xf;
    info.tid = flags & no_class || tid >= no_tid ? no_tid : cast(ubyte)tid;
    return true;
}

// 0: as it was on the air, 1: with an 802.11 header, 2: Ethernet.
uint packet_format(scope const(uint)[] header)
    => header[25] >> 8 & 3;

uint packet_length(scope const(uint)[] header)
    => header[24] & 0x3fff;

// Bytes between the header and the packet.
uint packet_padding(scope const(uint)[] header)
    => header[6] >> 26 & 3;

// How far above the noise floor it was, in dB.
uint packet_level(scope const(uint)[] header)
    => header[28] & 0xff;

// The 802.11 header as it was sent.
const(ubyte)[] original_header(return scope const(uint)[] header)
    => cast(const(ubyte)[])header[66 .. 96];

// Room for the state of one receive queue, which holds up to 256 frames. Aligned to 128 bytes.
alias ReceiveQueue = uint[128];

// Frames without a traffic class have a queue of their own.
enum uint classless_queue = 16;

void prepare_queue(ref ReceiveQueue queue, uint tid, uint window, uint sequence)
{
    enum uint hardware_owns = 4, kind = 8, extension = 9;
    static immutable ubyte[8] access_class = [0, 1, 1, 0, 2, 2, 3, 3];
    const classless = tid == classless_queue;
    if (window < (classless ? 1 : 2))
        window = classless ? 1 : 2;
    queue = 0;
    queue[0] = 0xdd_beef << 8 | kind << 4 | hardware_owns;
    queue[1] = tid;
    queue[2] = 1 | 1 << 1 | (classless ? 0 : access_class[tid]) << 5 | (window == 1 ? 1 << 8 : 0) | (window - 1) << 11 | 1 << 25;
    queue[3] = sequence << 1;
    if (classless)
        return;
    static immutable uint[3] marks = [0xad_beef, 0xbd_beef, 0xcd_beef];
    foreach (i, mark; marks)
        queue[32 + i * 32] = mark << 8 | extension << 4 | hardware_owns;
}


// ---- sending ----

struct SendOrder
{
    uint memory;
    ushort length, slot;
    ubyte radio, radio_id;  // its place in the list, and the firmware's number for it
    ubyte link;
    ubyte tid;
    bool station;           // then every frame goes to the access point that `peer` and `hash` name
    ushort peer, hash;
}

// Fills an entry of the send ring. The first of its eight words never changes.
void order_send(uint* entry, ref const SendOrder order)
{
    enum uint returned_to_us = 3, by_receiver = 1, tid_given = 1 << 21;
    entry[1] = order.memory;
    entry[2] = order.slot << 11 | returned_to_us << 8;
    entry[3] = Encapsulation.ethernet << 2 | (order.station ? 1 : 0) << 12 | by_receiver << 14 | (1 | order.link << 2 | order.radio_id << 10) << 16;
    entry[4] = order.length;
    entry[5] = tid_given | (order.tid & 0xf) << 22 | order.radio << 26;
    entry[6] = order.station ? order.peer << 6 | (order.hash & 0xf) << 26 : 0;
    entry[7] = 0;
}

// Reads an entry of the ring of sent frames. Returns the slot.
uint sent_slot(const(uint)* entry, out bool acknowledged)
{
    enum uint by_firmware = 3;
    acknowledged = (entry[2] & 7) == by_firmware ? (entry[2] >> 9 & 0xf) == 0 : (entry[2] >> 13 & 0xf) == 0;
    return entry[1] >> 11;
}


unittest
{
    static assert(Encapsulation.ethernet == 2);

    uint[receive_header] header;
    header[6] = 2 << 26;
    header[20] = 1 << 2;
    header[21] = 1u << 31;
    header[24] = 1514;
    header[25] = 2 << 8;
    header[28] = 41;
    header[35] = 0x123 << 20 | 1 << 19;
    header[36] = 6 << 2 | 5 << 14;
    header[37] = 0x1122_3344;
    header[38] = 0x5566;
    header[66] = 0x88;
    Received info;
    assert(describe_received(header[], header[], info));
    assert(!info.raw && info.group && info.retry && info.sequence == 0x123 && info.encryption == 6 && info.tid == 5 && info.packet_number == 0x5566_1122_3344);
    assert(packet_length(header[]) == 1514 && packet_padding(header[]) == 2 && packet_level(header[]) == 41 && original_header(header[])[0] == 0x88);
    uint[receive_header] end = header;
    end[20] |= 1u << 31;
    assert(!describe_received(header[], end[], info));
    header[20] |= 1 << 6 | 1 << 30;
    assert(!describe_received(header[], header[], info));
    header[25] = 0;
    assert(describe_received(header[], header[], info) && info.raw && !info.stranger && info.tid == no_tid);

    const uint[8] received = [0, 77 << 11, 0, 9, 3, 0, 0, 1 << 9];
    const entry = ReceivedEntry(received.ptr);
    assert(entry.cookie == 77 && entry.peer == 9 && entry.good && entry.first && entry.last && !entry.more);

    align(128) ReceiveQueue queue = void;
    prepare_queue(queue, 6, 64, 5);
    assert(queue[0] == 0xddbe_ef84 && queue[1] == 6 && queue[2] == (3 | 3 << 5 | 63 << 11 | 1 << 25) && queue[3] == 10 && queue[96] == 0xcdbe_ef94);
    prepare_queue(queue, classless_queue, 1, 0);
    assert(queue[2] == (3 | 1 << 8 | 1 << 25) && queue[32] == 0);

    uint[8] order;
    order_send(order.ptr, SendOrder(0x5000_0000, 100, 12, 1, 2, 18, 4, true, 300, 0x1234));
    assert(order[1] == 0x5000_0000 && order[2] == (12 << 11 | 3 << 8) && order[3] == ((1 | 18 << 2 | 2 << 10) << 16 | 1 << 14 | 1 << 12 | 2 << 2));
    assert(order[4] == 100 && order[5] == (1 << 21 | 4 << 22 | 1 << 26) && order[6] == (300 << 6 | 4 << 26));

    bool acknowledged;
    uint[8] sent = [0, 12 << 11, 0, 0, 0, 0, 0, 0];
    assert(sent_slot(sent.ptr, acknowledged) == 12 && acknowledged);
    sent[2] = 3 | 2 << 9;
    sent_slot(sent.ptr, acknowledged);
    assert(!acknowledged);
}
