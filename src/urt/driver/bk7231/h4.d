/// In-memory H4 transport for the Beken controllers. Requests belong to
/// the controller until their completion, including across partial reads.
/// Only the service loop runs callbacks. Either callback may post again.
module urt.driver.bk7231.h4;

version (BekenNative):

import urt.driver.hci_host : HciPacket, is_acl_for;
import urt.driver.irq : irq_critical;
import urt.mem.ring : RingBuffer;

nothrow @nogc:

package:

void open_transport(void function() nothrow @nogc wake)
{
    auto guard = irq_critical();
    assert(wake && !enabled);
    notify = wake;
    fault = false;
    enabled = flowing = true;
}

// Disable both radio interrupt sources and quiesce the controller first.
void close_transport()
{
    auto guard = irq_critical();
    ++epoch;
    enabled = flowing = false;
    commands.purge();
    partial = 0;
    read = write = Transfer.init;
}

bool transport_failed()
{
    auto guard = irq_critical();
    return fault;
}

// The host and this queue have a single owner in the main loop.
bool send_packet(const(ubyte)[] bytes)
{
    if (!enabled || !bytes.length || commands.available() < bytes.length)
        return false;
    if (commands.write(bytes) != bytes.length)
        return false;
    notify();
    return true;
}

// Drops the data queued for a connection. The controller may already
// have the start of the first packet, so the rest of that one stays.
void forget_packets(ushort handle)
{
    size_t left = commands.pending();
    size_t size = partial;
    for (bool keep = true; left; left -= size, size = 0)
    {
        ubyte[5] head = void;
        size_t n;
        if (!size)
        {
            size = packet_size(0);
            n = commands.read(head[0 .. 4]);
            keep = !is_acl_for(head[0 .. n], handle);
            if (keep)
                commands.write(head[0 .. n]);
        }
        foreach (_; n .. size)
        {
            commands.read(head[0 .. 1]);
            if (keep)
                commands.write(head[0 .. 1]);
        }
    }
}

alias Consume = size_t function(const(ubyte)[]) nothrow @nogc;

// Returns true when one transfer progressed. The caller bounds each batch.
bool service_transport(Consume consume)
{
    Transfer item;
    immutable current = epoch;
    bool output;
    {
        auto guard = irq_critical();
        if (!enabled || fault)
            return false;
        if (write.done)
        {
            output = true;
            item = write;
            write = Transfer.init;
        }
        else if (flowing && read.done && (!read.data.length || !commands.empty()))
        {
            item = read;
            read = Transfer.init;
        }
        else
            return false;
    }
    if (output)
    {
        while (item.data.length)
        {
            immutable used = consume(item.data);
            if (current != epoch)
                return false;
            if (!used || used > item.data.length)
            {
                fault = true;
                return false;
            }
            item.data = item.data[used .. $];
        }
    }
    // The controller asks for a packet in parts, each from the completion of
    // the last. Finish the packet here, before it can close or reuse a link.
    else while (true)
    {
        immutable n = take(item.data);
        if (n < item.data.length)
        {
            item.data = item.data[n .. $];
            auto guard = irq_critical();
            if (read.done)
                fault = true;
            else
                read = item;
            return true;
        }
        item.done(item.context, 0);
        auto guard = irq_critical();
        if (current != epoch || !partial || fault || !read.done)
            return current == epoch;
        item = read;
        read = Transfer.init;
    }
    item.done(item.context, 0);
    return current == epoch;
}

private:

alias Completion = extern(C) void function(void*, ubyte) nothrow @nogc;
alias Request = extern(C) void function(ubyte*, uint, Completion, void*) nothrow @nogc;

struct Interface
{
    Request read, write;
    extern(C) void function() nothrow @nogc flow_on;
    extern(C) bool function() nothrow @nogc flow_off;
}

struct Transfer
{
    ubyte[] data;
    Completion done;
    void* context;
}

__gshared Transfer read, write;
version (BK7231N)
    enum queue_size = 256;  // it only scans, so this holds commands but no connection data
else
    enum queue_size = 1024;
__gshared RingBuffer!(queue_size + 1) commands;
__gshared void function() nothrow @nogc notify;
__gshared size_t partial;
__gshared bool enabled, fault;
__gshared uint epoch;

size_t packet_size(size_t at)
{
    ubyte peek(size_t i)
        => (cast(ubyte[])commands.buffer[])[(commands.readCur + at + i) % commands.capacity];
    return peek(0) == HciPacket.acl ? 5 + (peek(3) | peek(4) << 8) : 4 + peek(3);
}

// Reads queued bytes, keeping count of what is left of the last packet.
size_t take(ubyte[] data)
{
    size_t at = partial;
    immutable end = data.length < commands.pending() ? data.length : commands.pending();
    while (at < end)
        at += packet_size(at);
    partial = at - end;
    return commands.read(data);
}

void submit(ref Transfer t, ubyte* data, uint count, Completion done, void* context)
{
    {
        auto guard = irq_critical();
        if (!enabled)
            return;
        if (t.done || !done || (!data && count))
            fault = true;
        else
            t = Transfer(data[0 .. count], done, context);
    }
    notify();
}

extern(C) void receive(ubyte* data, uint count, Completion done, void* context)
{
    submit(read, data, count, done, context);
}

extern(C) void transmit(ubyte* data, uint count, Completion done, void* context)
{
    submit(write, data, count, done, context);
}

__gshared bool flowing;

extern(C) void flow_on()
{
    flowing = true;
    if (enabled)
        notify();
}

extern(C) bool flow_off()
{
    // The rest of a packet must not wait while its link closes.
    if (partial)
        return false;
    flowing = false;
    return true;
}

immutable Interface controller = Interface(&receive, &transmit, &flow_on, &flow_off);

extern(C) const(Interface)* __wrap_rwip_eif_get(ubyte index)
    => index == 0 ? &controller : null;

unittest
{
    __gshared uint wakes, completions, consumed;
    __gshared ubyte[4] tail;
    static void signal() nothrow @nogc { ++wakes; }
    extern(C) static void done(void* context, ubyte status) nothrow @nogc
    {
        assert(!status && context == &wakes);
        if (++completions == 1)
            controller.read(tail.ptr, 4, &done, &wakes);
    }
    static size_t accept(const(ubyte)[] bytes) nothrow @nogc
    {
        assert(bytes[0] == ++consumed);
        return 1;
    }
    static size_t stop(const(ubyte)[] bytes) nothrow @nogc
    {
        close_transport();
        return 1;
    }

    open_transport(&signal);
    ubyte[4] test = [1, 2, 3, 4];
    static immutable ubyte[4] command = [1, 3, 12, 0];
    static immutable ubyte[7] data = [2, 0x40, 0x20, 2, 0, 0xaa, 0xbb];
    static immutable ubyte[6] other = [2, 0x41, 0x20, 1, 0, 0xcc];
    ubyte first;
    controller.read(&first, 1, &done, &wakes);
    assert(send_packet(command[]));
    assert(!completions && wakes == 2);
    assert(service_transport(&accept) && first == 1 && tail[0 .. 3] == command[1 .. $] && completions == 1);
    assert(!service_transport(&accept));
    assert(controller.flow_off());
    assert(send_packet(data[]) && !service_transport(&accept));
    controller.flow_on();
    assert(service_transport(&accept) && tail[3] == data[0] && completions == 2);
    assert(send_packet(data[]) && send_packet(other[]) && send_packet(data[]) && send_packet(command[]));
    forget_packets(0x40);
    ubyte[16] kept = void;
    assert(take(kept[]) == 16 && kept[0 .. 6] == data[1 .. $] && kept[6 .. 12] == other[] && kept[12 .. $] == command[]);
    assert(!partial && commands.empty());
    __gshared ubyte[7] parts;
    extern(C) static void next(void* context, ubyte) nothrow @nogc
    {
        assert(controller.flow_off() == (context == &parts[5]));
        if (context == &parts[0])
            controller.read(&parts[1], 4, &next, &parts[1]);
        else if (context == &parts[1])
            controller.read(&parts[5], 2, &next, &parts[5]);
    }
    controller.read(&parts[0], 1, &next, &parts[0]);
    assert(send_packet(data[]) && send_packet(other[]));
    assert(service_transport(&accept) && parts[] == data[] && !partial && !flowing);
    controller.flow_on();
    assert(!service_transport(&accept) && commands.pending() == other.length);
    forget_packets(0x41);
    assert(commands.empty());
    controller.write(test.ptr, 4, &done, &wakes);
    assert(service_transport(&accept) && consumed == 4 && completions == 3);
    foreach (i; 0 .. queue_size / command.length)
        assert(send_packet(command[]));
    assert(!send_packet(command[]) && commands.pending() == queue_size);
    controller.write(test.ptr, 4, &done, &wakes);
    assert(!service_transport(&stop) && completions == 3);
    open_transport(&signal);
    controller.read(&first, 1, &done, &wakes);
    assert(!service_transport(&accept));
    controller.read(&first, 1, &done, &wakes);
    assert(transport_failed() && !service_transport(&accept));
    close_transport();
}
