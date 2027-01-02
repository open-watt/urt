// The copy engine: one-way message pipes to and from the radio firmware, per Linux's ath11k ce.c and hal.c.
module urt.driver.ipq6010.pipes;

import urt.driver.ipq6010.ring;
import urt.mem.alloc : alloc, free, MemFlags;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum size_t pipe_message_max = 2048;

// Messages we send.
struct OutPipe
{
nothrow @nogc:

    @disable this(this);

    ~this()
    {
        free(_memory);
    }

    bool start(uint pipe)
    {
        enum size_t ring_size = entries * words * 4;
        if (!_memory.ptr)
            _memory = cast(ubyte[])alloc(ring_size + buffer_size * entries + 4, 64, MemFlags.dma);
        if (!_memory.ptr)
            return false;
        const registers = copy_engine + pipe * pipe_stride;
        _buffers = _memory.ptr + ring_size;
        _ring = Ring(cast(uint*)_memory.ptr, entries, words);
        _ring.start_ours(registers, registers + 0x400, cast(uint*)(_buffers + buffer_size * entries), 1, 0);
        return true;
    }

    // The message, or null if the radio has yet to take earlier ones. Fill it, then call send().
    ubyte[] message()
        => _ring.room ? _buffers[_ring.at / words * buffer_size .. (_ring.at / words + 1) * buffer_size] : null;

    void send(size_t length, ushort tag)
    {
        auto entry = _ring.entry();
        volatileStore(entry, address(message.ptr));
        volatileStore(entry + 1, cast(uint)length << 16);
        volatileStore(entry + 2, tag);
        volatileStore(entry + 3, 0);
        _ring.advance();
        _ring.publish();
    }


private:

    enum uint entries = 64, words = 4;
    enum size_t buffer_size = pipe_message_max;

    Ring _ring;
    ubyte[] _memory;
    ubyte* _buffers;
}

// Messages from the radio.
struct InPipe
{
nothrow @nogc:

    alias Receive = void function(const(ubyte)[] message) nothrow @nogc;

    @disable this(this);

    ~this()
    {
        free(_memory);
    }

    bool start(uint pipe, Receive receive)
    {
        enum size_t empty_size = entries * empty_words * 4, done_size = entries * done_words * 4;
        if (!_memory.ptr)
            _memory = cast(ubyte[])alloc(empty_size + done_size + pipe_message_max * entries + 8, 64, MemFlags.dma);
        if (!_memory.ptr)
            return false;
        const registers = copy_engine + pipe * pipe_stride + 0x1000;
        _receive = receive;
        _buffers = _memory.ptr + empty_size + done_size;
        auto marks = cast(uint*)(_buffers + pipe_message_max * entries);

        _empty = Ring(cast(uint*)_memory.ptr, entries, empty_words);
        _empty.start_ours(registers, registers + 0x400, marks, 0, 0);
        write(registers + 0xb0, read(registers + 0xb0) & 0xffff_0000 | pipe_message_max);
        _done = Ring(cast(uint*)(_memory.ptr + empty_size), entries, done_words);
        _done.start_theirs(registers + 0x58, registers + 0x408, marks + 1, 1, 4096, 80 + pipe);

        _taken = 0;
        foreach (ubyte i; 0 .. entries - 1)
            offer(i);
        _empty.publish();
        // Signals when a message arrives.
        enum uint arrived = 1 << 12;
        write(copy_engine_signals, read(copy_engine_signals) | arrived << pipe);
        write(copy_engine_signals + 4, read(copy_engine_signals + 4) | 1 << pipe);
        return true;
    }

    // Handles everything that has arrived.
    void service()
    {
        bool any;
        while (_done.waiting)
        {
            auto entry = _done.entry();
            const length = volatileLoad(entry) >> 16;
            if (!length)
                break;
            volatileStore(entry, 0);
            _done.advance();
            const buffer = _offered[_taken];
            _taken = (_taken + 1) % entries;
            if (length <= pipe_message_max)
                _receive((_buffers + buffer * pipe_message_max)[0 .. length]);
            offer(buffer);
            any = true;
        }
        if (!any)
            return;
        _done.publish();
        _empty.publish();
    }


private:

    enum uint entries = 32, empty_words = 2, done_words = 4;

    Ring _empty, _done;
    Receive _receive;
    ubyte[] _memory;
    ubyte* _buffers;
    uint _taken;

    // The buffers come back in the order they were offered.
    ubyte[entries] _offered;

    void offer(ubyte buffer)
    {
        _offered[_empty.at / empty_words] = buffer;
        auto entry = _empty.entry();
        volatileStore(entry, address(_buffers + buffer * pipe_message_max));
        volatileStore(entry + 1, 0);
        _empty.advance();
    }
}


private:

enum size_t copy_engine_signals = radio_registers + 0xa1_803c;
enum size_t copy_engine = radio_registers + 0xa0_0000, pipe_stride = 0x2000;
