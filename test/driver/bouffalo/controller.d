// A Bluetooth controller that answers each command, and the first packet of a link, in its task's next turn.
module model.bluetooth;

nothrow @nogc:

__gshared void function(const(ubyte)[] packet) nothrow @nogc deliver;
__gshared uint requests;        // what the host has sent on the link

bool command_sent(const(ubyte)[] packet)
{
    if (packet[0] == 2)
    {
        ++requests;
        agree = requests == 1;
        return true;
    }
    assert(packet[0] == 1 && !op);
    op = packet[1] | packet[2] << 8;
    return true;
}

bool answer()
{
    if (agree)
    {
        agree = false;
        send(4, 0x13, 5, 1, 0x40, 0, 1, 0);
        send(2, 0x40, 0x20, 7, 0, 3, 0, 4, 0, 3, 185, 0);   // the packet size
        return true;
    }
    if (!op)
        return false;
    const low = cast(ubyte)op, high = cast(ubyte)(op >> 8);
    const was = op;
    op = 0;
    switch (was)
    {
        case 0x1009:
            send(4, 0x0e, 10, 1, low, high, 0, 1, 2, 3, 4, 5, 6);
            break;
        case 0x2002:    // 27-byte buffers for four packets
            send(4, 0x0e, 7, 1, low, high, 0, 27, 0, 4);
            break;
        case 0x200d:
            send(4, 0x0f, 4, 0, 1, low, high);
            send(4, 0x3e, 19, 1, 0, 0x40, 0, 0, 1, 5, 4, 3, 2, 1, 0xc0, 24, 0, 0, 0, 0xf4, 1, 0);
            break;
        default:
            send(4, 0x0e, 4, 1, low, high, 0);
            break;
    }
    return true;
}


private:

__gshared uint op;
__gshared bool agree;

void send(const(ubyte)[] packet...)
{
    deliver(packet);
}
