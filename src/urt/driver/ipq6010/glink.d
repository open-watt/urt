// One message channel to the radio processor through two rings in shared memory, per Linux's qcom_glink_native.c and qcom_glink_smem.c.
module urt.driver.ipq6010.glink;

import urt.array;
import urt.mem.alloc : alloc, free;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

struct Glink
{
nothrow @nogc:

    alias Receive = void function(const(ubyte)[] message) nothrow @nogc;

    bool failed;

    @disable this(this);

    ~this()
    {
        foreach (ref buffer; _buffers[])
            free(buffer.memory);
    }

    bool open() const
        => _open;

    // `marks` holds the read and write positions of our ring, then those of theirs.
    void start(ubyte[] marks, ubyte[] outgoing, void function() nothrow @nogc ring, Receive receive)
    {
        failed = _open = _asked = false;
        _incoming = null;
        _rooms.clear();
        foreach (ref buffer; _buffers[])
            free(buffer.memory);
        _buffers.clear();
        _marks = cast(uint*)marks.ptr;
        _outgoing = outgoing;
        _ring = ring;
        _receive = receive;
        volatileStore(_marks + Mark.out_write, 0);
        volatileStore(_marks + Mark.in_read, 0);
        command(Command.version_, 1, feature_reuse);
    }

    bool has_incoming() const
        => _incoming.ptr !is null;

    // The other side makes its ring once it has found ours.
    void set_incoming(const(ubyte)[] ring)
    {
        _incoming = ring;
    }

    // Returns false if the other side has no room for the message yet.
    bool send(const(ubyte)[] message)
    {
        if (!_open)
            return false;
        Room* best;
        foreach (ref room; _rooms[])
        {
            if (!room.used && room.size >= message.length && (!best || room.size < best.size))
                best = &room;
        }
        if (!best)
        {
            if (!_asked)
            {
                _asked = true;
                command(Command.room_request, channel, cast(uint)message.length);
            }
            return false;
        }
        const uint[2] sizes = [cast(uint)message.length, 0];
        if (!write(Command.data, channel, best.id, cast(const(ubyte)[])sizes[], message))
            return false;
        best.used = true;
        return true;
    }

    // Handles everything the other side has written. Call it after its interrupt.
    void service()
    {
        while (has_incoming && !failed)
        {
            const available = incoming_length();
            if (available < 8)
                return;
            uint[2] header = void;
            peek(0, cast(ubyte[])header[]);
            const command_ = header[0] & 0xffff, id = header[0] >> 16, value = header[1];
            size_t length = 8;
            switch (command_)
            {
            case Command.open:
                length += value;
                break;
            case Command.room:
                length += size_t(value) * 8;
                break;
            case Command.data:
            case Command.data_more:
                uint[2] sizes = void;
                if (available < 16)
                    return;
                peek(8, cast(ubyte[])sizes[]);
                length += 8 + size_t(sizes[0]);
                break;
            default:
                break;
            }
            length = (length + 7) & ~size_t(7);
            if (length > _incoming.length)
            {
                failed = true;
                return;
            }
            if (length > available)
                return;
            handle(command_, id, value);
            auto at = volatileLoad(_marks + Mark.in_read) + length;
            if (at >= _incoming.length)
                at -= _incoming.length;
            barrier();
            volatileStore(_marks + Mark.in_read, cast(uint)at);
        }
    }


private:

    enum Command : ushort { version_, version_ack, open, close, open_ack, room, done, room_request, room_reply, data, close_ack = 11, data_more, read_notify, done_reuse, signals }
    enum Mark { out_read, out_write, in_read, in_write }
    enum ushort channel = 1;
    enum uint feature_reuse = 1;

    // Room the other side has for a message.
    struct Room
    {
        uint id, size;
        bool used;
    }

    struct Buffer
    {
        ubyte[] memory;
        size_t used;
    }

    uint* _marks;
    ubyte[] _outgoing;
    const(ubyte)[] _incoming;
    void function() nothrow @nogc _ring;
    Receive _receive;
    Array!Room _rooms;
    Array!Buffer _buffers;
    ushort _remote;
    bool _open, _asked;

    void handle(uint command_, uint id, uint value)
    {
        switch (command_)
        {
        case Command.version_:
            command(Command.version_ack, 1, value & feature_reuse);
            break;
        case Command.open:
            static immutable char[7] name = "IPCRTR\0";
            ubyte[7] theirs = void;
            if (value != name.length)
                break;
            peek(8, theirs[]);
            if (theirs != cast(const(ubyte)[])name[])
                break;
            _remote = cast(ushort)id;
            command(Command.open_ack, _remote, 0);
            write(Command.open, channel, name.length, cast(const(ubyte)[])name[], null);
            break;
        case Command.open_ack:
            if (id != channel || _open)
                break;
            _open = true;
            foreach (i; 0 .. 5)
                offer(1024);
            break;
        case Command.close:
            if (id == _remote)
            {
                command(Command.close_ack, _remote, 0);
                _open = false;
            }
            break;
        case Command.room:
            if (id != _remote)
                break;
            foreach (i; 0 .. value)
            {
                uint[2] pair = void;
                peek(8 + i * 8, cast(ubyte[])pair[]);
                _rooms ~= Room(pair[1], pair[0]);
            }
            _asked = false;
            break;
        case Command.done:
        case Command.done_reuse:
            foreach (i, ref room; _rooms[])
            {
                if (room.id != value)
                    continue;
                if (command_ == Command.done_reuse)
                    room.used = false;
                else
                    _rooms.remove(i);
                break;
            }
            break;
        case Command.room_request:
            command(Command.room_reply, channel, offer(value));
            break;
        case Command.room_reply:
            if (!value)
                _asked = false;
            break;
        case Command.data:
        case Command.data_more:
            uint[2] sizes = void;
            peek(8, cast(ubyte[])sizes[]);
            if (id != _remote || value - 1 >= _buffers.length)
                break;
            auto buffer = &_buffers[value - 1];
            if (sizes[0] > buffer.memory.length - buffer.used)
            {
                failed = true;
                break;
            }
            peek(16, buffer.memory[buffer.used .. buffer.used + sizes[0]]);
            buffer.used += sizes[0];
            if (sizes[1])
                break;
            _receive(buffer.memory[0 .. buffer.used]);
            _buffers[value - 1].used = 0;
            command(Command.done_reuse, channel, value);
            break;
        case Command.read_notify:
            _ring();
            break;
        default:
            break;
        }
    }

    // Tells the other side about a buffer it may fill, again and again.
    bool offer(uint size)
    {
        auto memory = cast(ubyte[])alloc(size);
        if (!memory.ptr)
            return false;
        _buffers ~= Buffer(memory);
        const uint[2] pair = [size, cast(uint)_buffers.length];
        return write(Command.room, channel, 1, cast(const(ubyte)[])pair[], null);
    }

    void command(Command command_, uint id, uint value)
    {
        write(command_, id, value, null, null);
    }

    bool write(Command command_, uint id, uint value, const(ubyte)[] first, const(ubyte)[] second)
    {
        // The ring keeps 16 bytes back, as in Linux.
        const length = (8 + first.length + second.length + 7) & ~size_t(7);
        const from = volatileLoad(_marks + Mark.out_read);
        uint at = volatileLoad(_marks + Mark.out_write);
        const space = from <= at ? _outgoing.length - at + from : from - at;
        if (length + 16 > space)
        {
            failed = true;
            return false;
        }
        const uint[2] header = [command_ | id << 16, value];
        const end = (at + length) % _outgoing.length;
        const(ubyte)[][3] parts = [cast(const(ubyte)[])header[], first, second];
        foreach (part; parts)
        {
            foreach (b; part)
            {
                _outgoing[at] = b;
                if (++at == _outgoing.length)
                    at = 0;
            }
        }
        barrier();
        volatileStore(_marks + Mark.out_write, cast(uint)end);
        _ring();
        return true;
    }

    size_t incoming_length()
    {
        const to = volatileLoad(_marks + Mark.in_write), from = volatileLoad(_marks + Mark.in_read);
        if (to >= _incoming.length || from >= _incoming.length)
        {
            failed = true;
            return 0;
        }
        barrier();
        return to < from ? _incoming.length - from + to : to - from;
    }

    void peek(size_t offset, ubyte[] to)
    {
        size_t at = volatileLoad(_marks + Mark.in_read) + offset;
        foreach (ref b; to)
        {
            if (at >= _incoming.length)
                at -= _incoming.length;
            b = _incoming[at++];
        }
    }
}


private:

void barrier()
{
    version (IPQ6010)
        asm nothrow @nogc { "dsb sy" ::: "memory"; }
}


unittest
{
    static struct Side
    {
        ubyte[256] ring;
        uint at;
    }
    static align(8) uint[4] marks;
    static Side ours, theirs;
    static uint rings, messages;
    static ubyte[40] last;
    static size_t last_length;

    static void put(const(uint)[] words...)
    {
        foreach (w; words)
        {
            foreach (i; 0 .. 4)
            {
                theirs.ring[theirs.at] = cast(ubyte)(w >> i * 8);
                theirs.at = (theirs.at + 1) % 256;
            }
        }
        marks[3] = theirs.at;
    }
    static void expect(const(uint)[] words...)
    {
        foreach (w; words)
        {
            uint got;
            foreach (i; 0 .. 4)
            {
                got |= ours.ring[ours.at] << i * 8;
                ours.at = (ours.at + 1) % 256;
            }
            assert(got == w);
        }
        marks[0] = ours.at;
    }

    Glink link;
    link.start(cast(ubyte[])marks[], ours.ring[], () { ++rings; }, (const(ubyte)[] message) {
        ++messages;
        last_length = message.length;
        last[0 .. message.length] = message[];
    });
    expect(0x0001_0000, 1);
    put(0x0001_0000, 1, 0x0001_0001, 1);
    link.service();
    link.set_incoming(theirs.ring[]);
    link.service();
    expect(0x0001_0001, 1);

    // A half-written command waits.
    put(0x0007_0002, 7, 0x5243_5049);
    link.service();
    assert(marks[0] == marks[1]);
    put(0x0000_5254);
    link.service();
    expect(0x0007_0004, 0, 0x0001_0002, 7, 0x5243_5049, 0x0000_5254);
    assert(!link.open && !link.send(last[0 .. 4]));
    put(0x0001_0004, 0);
    link.service();
    assert(link.open);
    foreach (i; 0 .. 5)
        expect(0x0001_0005, 1, 1024, i + 1);

    // Without room, one request goes out.
    assert(!link.send(last[0 .. 20]) && !link.send(last[0 .. 20]));
    expect(0x0001_0007, 20);
    put(0x0007_0008, 1, 0x0007_0005, 2, 64, 9, 32, 5);
    link.service();
    const ubyte[6] hello = [1, 2, 3, 4, 5, 6];
    assert(link.send(hello[]));
    expect(0x0001_0009, 5, 6, 0, 0x0403_0201);
    ours.at += 4;
    marks[0] = ours.at;
    put(0x0007_000e, 5);
    link.service();
    assert(link.send(hello[0 .. 4]));
    expect(0x0001_0009, 5, 4, 0, 0x0403_0201);
    ours.at += 4;
    marks[0] = ours.at;

    // A message in two parts, across the end of the ring.
    put(0x0007_0009, 2, 8, 4, 0x1111_1111, 0x2222_2222);
    link.service();
    assert(!messages);
    put(0x0007_000c, 2, 4, 0, 0x3333_3333, 0);
    link.service();
    assert(messages == 1 && last_length == 12 && last[0] == 0x11 && last[11] == 0x33);
    expect(0x0001_000e, 2);
    foreach (i; 0 .. 12)
    {
        put(0x0007_0009, 1, 8, 0, i, ~i);
        link.service();
        expect(0x0001_000e, 1);
        assert(last_length == 8 && last[0] == i && last[4] == cast(ubyte)~i);
    }
    assert(messages == 13 && !link.failed);

    // More than the buffer holds.
    put(0x0007_0009, 1, 2000, 0);
    link.service();
    assert(link.failed);
}
