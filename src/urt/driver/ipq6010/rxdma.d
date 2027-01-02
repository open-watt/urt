// The memory that each radio receives frames into, per Linux's ath11k dp_rx.c.
module urt.driver.ipq6010.rxdma;

import urt.driver.ipq6010.htt;
import urt.driver.ipq6010.ring;
import urt.driver.qualcomm.dma : dma_complete_rx, dma_prepare_rx;
import urt.mem.alloc : alloc, free, MemFlags;

nothrow @nogc:

enum size_t receive_buffer_size = 2048;

struct ReceiveMemory
{
nothrow @nogc:

    enum uint entries = 2048;

    bool started;

    @disable this(this);

    ~this()
    {
        free(_rings);
        free(_buffers);
    }

    // Call it once the firmware has set up the radios, then send it a description of each ring.
    bool start(uint radio)
    {
        enum size_t refill_size = entries * refill_words * 4, error_size = error_entries * error_words * 4;
        _radio = cast(ubyte)radio;
        if (!_rings.ptr)
            _rings = cast(ubyte[])alloc(refill_size + error_size + 16, 64, MemFlags.dma);
        if (!_buffers.ptr)
            _buffers = cast(ubyte[])alloc(entries * receive_buffer_size, 128);
        if (!_rings.ptr || !_buffers.ptr)
            return false;
        auto marks = cast(uint*)(_rings.ptr + refill_size + error_size);
        _refill = Ring(cast(uint*)_rings.ptr, entries, refill_words);
        _refill.start_shared(marks, marks + 1);
        _errors = Ring(cast(uint*)(_rings.ptr + refill_size), error_entries, error_words);
        _errors.start_shared(marks + 2, marks + 3);
        dma_prepare_rx(_buffers.ptr, _buffers.length);
        foreach (i; 0 .. entries - 1)
            offer(i);
        _refill.publish();
        started = true;
        return true;
    }

    RingDescription describe(RadioRing ring)
    {
        const refill = ring == RadioRing.refill;
        auto marks = cast(uint*)_rings.ptr + _rings.length / 4 - 4;
        auto r = refill ? &_refill : &_errors;
        return RingDescription(ring, _radio, address(r.memory), r.entries * r.words, r.words, address(marks + (refill ? 1 : 2)), address(marks + (refill ? 0 : 3)),
            refill ? 0 : 1, refill ? 500 : 256, refill ? entries * refill_words / 8 : 0);
    }

    // What the radio wrote to the buffer that a descriptor names.
    ubyte[] buffer(uint cookie)
    {
        const index = cookie & 0x3_ffff;
        if (!started || index >= entries)
            return null;
        auto memory = _buffers[index * receive_buffer_size .. (index + 1) * receive_buffer_size];
        dma_complete_rx(memory.ptr, memory.length);
        return memory;
    }

    // The same buffer, once buffer() has fetched it.
    uint* start_of(uint cookie)
        => cast(uint*)(_buffers.ptr + (cookie & 0x3_ffff) * receive_buffer_size);

    // Gives a buffer back. The radio sees it after publish().
    void recycle(uint cookie)
    {
        const index = cookie & 0x3_ffff;
        if (index >= entries)
            return;
        dma_prepare_rx(_buffers.ptr + index * receive_buffer_size, receive_buffer_size);
        offer(index);
    }

    void publish()
    {
        _refill.publish();
    }

    // Frames that the radio gave up on while they arrived.
    ref Ring errors() return
        => _errors;


private:

    enum uint refill_words = 2;
    enum uint error_entries = 1024, error_words = 8;
    enum uint returns_to_us = 6;

    ubyte _radio;
    Ring _refill, _errors;
    ubyte[] _rings, _buffers;

    void offer(uint index)
    {
        auto entry = _refill.entry();
        entry[0] = address(_buffers.ptr + index * receive_buffer_size);
        entry[1] = (_radio << 18 | index) << 11 | returns_to_us << 8;
        _refill.advance();
    }
}
