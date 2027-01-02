// The services the radio firmware offers over the copy engine's pipes, per Linux's ath11k htc.c.
module urt.driver.ipq6010.htc;

import urt.endian : littleEndianToNative, nativeToLittleEndian;

nothrow @nogc:

enum HtcStep : ubyte { off, greeting, data, control, control_2, open, failed }

// What is at each end of a message. Commands for the second radio have their own way in.
enum HtcEnd : ubyte { connection, data, control, control_2, none }

enum size_t htc_header = 8;

struct Htc
{
nothrow @nogc:

    HtcStep step;
    ushort credits, credit_size;

    void start()
    {
        this = Htc();
        step = HtcStep.greeting;
    }

    // Takes a message apart. Returns its end, with `message` cut down to the contents.
    HtcEnd receive(ref const(ubyte)[] message) const
    {
        if (message.length < htc_header)
            return HtcEnd.none;
        const length = message[2] | message[3] << 8;
        const trailer = message[1] & 2 ? message[4] : 0;
        if (length > message.length - htc_header || trailer >= length)
            return HtcEnd.none;
        const id = message[0];
        message = message[htc_header .. htc_header + length - trailer];
        if (!id)
            return HtcEnd.connection;
        foreach (end; HtcEnd.data .. HtcEnd.none)
        {
            if (_ids[end] == id)
                return end;
        }
        return HtcEnd.none;
    }

    // Handles a message about connections. Returns the length of the reply, which goes to the connection's own pipe.
    size_t connect(const(ubyte)[] message, ubyte[] reply)
    {
        if (message.length < 8)
            return 0;
        const kind = read(message, 0);
        if (step == HtcStep.greeting && kind == ready)
        {
            credits = read(message, 2);
            credit_size = read(message, 4);
            step = HtcStep.data;
        }
        else if (step >= HtcStep.data && step <= HtcStep.control_2 && kind == connected)
        {
            const end = cast(HtcEnd)(HtcEnd.data + step - HtcStep.data);
            if (read(message, 2) != services[end] || message[4] || !message[5])
            {
                step = HtcStep.failed;
                return 0;
            }
            _ids[end] = message[5];
            ++step;
        }
        else
            return 0;

        auto contents = reply[htc_header .. $];
        if (step == HtcStep.open)
        {
            contents[0 .. 12] = 0;
            contents[0] = complete;
            contents[4] = 2;        // no credits
            return finish(reply, HtcEnd.connection, 12);
        }
        const end = cast(HtcEnd)(HtcEnd.data + step - HtcStep.data);
        contents[0 .. 8] = 0;
        contents[0] = connect_to;
        contents[2 .. 4] = nativeToLittleEndian(cast(ushort)services[end]);
        contents[4] = 8;            // no credits
        if (end != HtcEnd.data)
            contents[5] = cast(ubyte)(credits / 2);
        return finish(reply, HtcEnd.connection, 8);
    }

    // Puts the header before contents of `length`.
    size_t finish(ubyte[] message, HtcEnd end, size_t length)
    {
        message[0 .. htc_header] = 0;
        message[0] = _ids[end];
        message[2 .. 4] = nativeToLittleEndian(cast(ushort)length);
        message[5] = _sequence[end]++;
        return htc_header + length;
    }

    ubyte id(HtcEnd end) const
        => _ids[end];


private:

    ubyte[HtcEnd.none] _ids, _sequence;
}


private:

enum ubyte ready = 1, connect_to = 2, connected = 3, complete = 5;

static immutable ushort[HtcEnd.none] services = [0x001, 0x300, 0x100, 0x105];

ushort read(const(ubyte)[] data, size_t at)
    => littleEndianToNative!ushort(data[at .. at + 2][0 .. 2]);


unittest
{
    Htc htc;
    ubyte[64] reply;
    htc.start();
    static immutable ubyte[16] greeting = [0, 0, 8, 0, 0, 0, 0, 0, 1, 0, 20, 0, 0, 8, 9, 0];
    const(ubyte)[] message = greeting[];
    assert(htc.receive(message) == HtcEnd.connection && message.length == 8);
    assert(htc.connect(message, reply[]) == 16 && htc.credits == 20 && htc.credit_size == 2048);
    static immutable ubyte[16] first = [0, 0, 8, 0, 0, 0, 0, 0, 2, 0, 0, 3, 8, 0, 0, 0];
    assert(reply[0 .. 16] == first);

    static immutable ubyte[4][3] changes = [[0, 1, 0, 2], [5, 1, 0, 3], [0, 3, 1, 1]];
    ubyte[12] answer = [3, 0, 0, 3, 0, 1, 0, 8, 0, 0, 0, 0];
    assert(htc.connect(answer[], reply[]) == 16 && reply[5] == 1 && reply[10 .. 12] == [0, 1] && reply[13] == 10);
    answer[2 .. 6] = changes[0];
    assert(htc.connect(answer[], reply[]) == 16 && reply[10 .. 12] == [5, 1]);
    answer[2 .. 6] = changes[1];
    assert(htc.connect(answer[], reply[]) == 20 && htc.step == HtcStep.open && reply[8] == 5 && reply[12] == 2);

    // The trailer isn't part of the contents.
    static immutable ubyte[16] event = [2, 2, 8, 0, 4, 0, 0, 0, 1, 2, 3, 4, 9, 9, 9, 9];
    message = event[];
    assert(htc.receive(message) == HtcEnd.control && message == [1, 2, 3, 4]);
    message = event[0 .. 12];
    assert(htc.receive(message) == HtcEnd.none);
    assert(htc.finish(reply[], HtcEnd.control_2, 20) == 28 && reply[0 .. 8] == [3, 0, 20, 0, 0, 0, 0, 0]);

    htc.start();
    htc.connect(greeting[8 .. 16], reply[]);
    answer[2 .. 6] = changes[2];
    assert(!htc.connect(answer[], reply[]) && htc.step == HtcStep.failed);
}