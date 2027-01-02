// The receive queues of peers, in which the hardware puts frames back in order, per Linux's ath11k dp_rx.c and hal_rx.c.
module urt.driver.ipq6010.queues;

import urt.driver.ipq6010.frames : classless_queue, prepare_queue, ReceiveQueue;
import urt.driver.ipq6010.ring : address, Ring;
import urt.mem.alloc : alloc, free, MemFlags;

nothrow @nogc:

enum uint peer_queues = 9;

struct PeerQueues
{
nothrow @nogc:

    align(128) ReceiveQueue[peer_queues] queues;
    private PeerQueues* _next;

    // The last queue takes frames without a traffic class.
    static uint tid(uint index)
        => index == peer_queues - 1 ? classless_queue : index;
}

PeerQueues* allocate_queues()
{
    auto memory = alloc(PeerQueues.sizeof, 128, MemFlags.dma);
    if (!memory.ptr)
        return null;
    auto made = cast(PeerQueues*)memory.ptr;
    foreach (uint i, ref queue; made.queues)
        prepare_queue(queue, PeerQueues.tid(i), 1, 0);
    made._next = null;
    return made;
}

// Queues that no peer uses any more. The hardware keeps parts of them in a cache, and the memory is free once it has let go of those.
struct RetiredQueues
{
nothrow @nogc:

    void add(PeerQueues* queues, ref Ring commands)
    {
        if (!queues)
            return;
        *(_last ? &_last._next : &_first) = queues;
        _last = queues;
        if (!_unsent)
            _unsent = queues;
        send(commands);
    }

    // The hardware has let go of the oldest.
    void finished()
    {
        if (!_first || _first is _unsent)
            return;
        auto queues = _first;
        _first = queues._next;
        if (!_first)
            _last = null;
        release(queues);
    }

    // Asks for as many as the ring has room for.
    void send(ref Ring commands)
    {
        bool any;
        for (; _unsent && commands.free >= commands_each; _unsent = _unsent._next)
        {
            any = true;
            enum uint change_valid = 1 << 9;
            foreach (ref queue; _unsent.queues)
                command(commands, Command.update, address(queue.ptr), change_valid, 0, false);
            foreach (i, ref queue; _unsent.queues)
            {
                const parts = i == peer_queues - 1 ? 1 : 4;
                foreach_reverse (part; 0 .. parts)
                    command(commands, Command.flush, address(queue.ptr + part * 32), 0, 0, i == peer_queues - 1);
            }
        }
        if (any)
            commands.publish();
    }

    // Call it only once the radio processor is off.
    void clear()
    {
        while (_first)
        {
            auto queues = _first;
            _first = queues._next;
            release(queues);
        }
        _last = _unsent = null;
    }


private:

    enum uint commands_each = peer_queues + (peer_queues - 1) * 4 + 1;

    PeerQueues* _first, _unsent, _last;
}

void release(PeerQueues* queues)
{
    free((cast(ubyte*)queues)[0 .. PeerQueues.sizeof]);
}

// A session of bundled frames begins with frame `sequence`, or ends with a window of one.
bool resize_queue(ref Ring commands, ref ReceiveQueue queue, uint window, uint sequence)
{
    enum uint change_window = 1 << 18, change_sequence = 1 << 26;
    if (!commands.free)
        return false;
    command(commands, Command.update, address(queue.ptr), change_window | change_sequence, (window < 2 ? 2 : window) - 1 | sequence << 11, false);
    commands.publish();
    return true;
}


private:

enum Command : uint { flush = 308, update = 419 }

void command(ref Ring commands, Command kind, uint memory, uint changes, uint values, bool report)
{
    enum uint size = 36;
    auto entry = commands.entry();
    entry[0] = kind << 1 | size << 10;
    entry[1] = commands.at / commands.words + 1 | (report ? 1 << 16 : 0);
    entry[2] = memory;
    entry[3] = changes;
    entry[4] = 0;
    entry[5] = values;
    entry[6 .. 10] = 0;
    commands.advance();
}
