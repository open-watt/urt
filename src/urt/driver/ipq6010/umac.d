// The rings that carry frames between us and both radios, per Linux's ath11k dp.c and hal.c.
module urt.driver.ipq6010.umac;

import urt.driver.ipq6010.ring;
import urt.mem.alloc : alloc, free, MemFlags;

nothrow @nogc:

enum UmacRing : ubyte
{
    idle,               // descriptors that the hardware chains frames with
    release,            // descriptors and buffers that we give back
    send,
    sent,
    received,
    refused,            // received frames that need a closer look
    discarded,          // buffers of frames that the radio gave up on
    queue_command,      // changes to the receive queues of peers
    queue_status,
}

__gshared Ring[UmacRing.max + 1] umac_rings;

// Call it before the firmware sets up the radios.
bool umac_start()
{
    if (!_memory.ptr)
    {
        size_t size = umac_rings.length * 4;
        foreach (ref p; places)
            size += p.entries * p.words * 4 + 63;
        _memory = cast(ubyte[])alloc(size, 64, MemFlags.dma);
        _links = cast(ubyte[])alloc(link_size * places[UmacRing.idle].entries, link_size, MemFlags.dma);
        if (!_memory.ptr || !_links.ptr)
        {
            free(_memory);
            free(_links);
            _memory = _links = null;
            return false;
        }
    }

    auto marks = cast(uint*)_memory.ptr;
    size_t at = umac_rings.length * 4;
    foreach (i, ref p; places)
    {
        at = at + 63 & ~size_t(63);
        auto ring = &umac_rings[i];
        *ring = Ring(cast(uint*)(_memory.ptr + at), p.entries, p.words);
        at += p.entries * p.words * 4;
        const registers = radio_registers + p.block + p.registers, positions = radio_registers + p.block + p.positions;
        if (p.ours)
            ring.start_ours(registers, positions, i == UmacRing.idle ? null : marks + i, p.batch, p.delay);
        else
            ring.start_theirs(registers, positions, marks + i, p.batch, p.delay, p.id);
    }

    auto idle = &umac_rings[UmacRing.idle];
    foreach (i; 0 .. idle.entries - 1)
    {
        auto entry = idle.entry();
        entry[0] = address(_links.ptr + i * link_size);
        entry[1] = 1 << 8;
        idle.advance();
    }
    idle.publish();

    auto send = &umac_rings[UmacRing.send];
    foreach (i; 0 .. send.entries)
        send.memory[i * send.words] = 28 << 10 | 324 << 1;
    auto command = &umac_rings[UmacRing.queue_command];
    foreach (i; 0 .. command.entries)
        command.memory[i * command.words + 1] = i + 1;
    barrier();

    // Everything goes to the first of the four receive rings, and a gap in the sequence holds frames back for 40 ms.
    write(radio_registers + reo, read(radio_registers + reo) & ~(7 << 23) | 1 << 3 | 1 << 2);
    foreach (i; 0 .. 4)
    {
        write(radio_registers + reo + 0x564 + i * 4, 40_000);
        write(radio_registers + reo + 0x004 + i * 4, 0x24_9249 << 8);
    }
    return true;
}

// The block at this address, or null if it isn't one of ours.
uint* link_block(uint at)
{
    const offset = at - address(_links.ptr);
    return offset < _links.length && !(offset % link_size) ? cast(uint*)(_links.ptr + offset) : null;
}


private:

import urt.driver.qualcomm.dma : barrier;

enum uint wbm = 0xa3_4000, reo = 0xa3_8000, tcl = 0xa4_4000;
enum size_t link_size = 128;

struct Place
{
    uint block;
    ushort registers, positions;
    ushort entries;
    ubyte words;
    bool ours;
    ubyte id;
    ubyte batch;
    ushort delay;
}

static immutable Place[umac_rings.length] places = [
    UmacRing.idle:          Place(wbm, 0x860, 0x30b0, 16384, 2, true, 104, 1, 256),
    UmacRing.release:       Place(wbm, 0x1d8, 0x3018, 64, 8, true, 105, 1, 256),
    UmacRing.send:          Place(tcl, 0x510, 0x2000, 512, 8, true, 16, 1, 256),
    UmacRing.sent:          Place(wbm, 0x910, 0x30c0, 1024, 8, false, 106, 128, 1000),
    UmacRing.received:      Place(reo, 0x29c, 0x3038, 2048, 16, false, 0, 128, 500),
    UmacRing.refused:       Place(reo, 0x3fc, 0x3058, 128, 16, false, 4, 1, 256),
    UmacRing.discarded:     Place(wbm, 0xa18, 0x30d8, 1024, 8, false, 109, 1, 256),
    UmacRing.queue_command: Place(reo, 0x194, 0x3020, 256, 10, true, 8, 1, 256),
    UmacRing.queue_status:  Place(reo, 0x504, 0x3070, 256, 26, false, 9, 1, 256),
];

__gshared ubyte[] _memory, _links;
