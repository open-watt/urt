/// KM4 to KM0 messages over the inter-processor channels.
module urt.driver.ameba.ipc;

version (AmebaD):

import core.volatile : volatileStore;

nothrow @nogc:

enum uint ipc_km4 = 0x4000_6000;

/// Posts `message` on `channel` and raises KM0's interrupt for it. Channels 0-10 carry the
/// message in their own register; higher channels share a table that KM0 reads through register 11.
void ipc_send(ubyte channel, uint message)
{
    if (channel >= 32)
        return;
    if (channel > 10)
    {
        _messages[channel] = message;
        volatileStore(cast(uint*)(ipc_km4 + 0x20 + 4 * 11), cast(uint)_messages.ptr);
    }
    else
        volatileStore(cast(uint*)(ipc_km4 + 0x20 + 4 * channel), message);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    IPC_INTRequest(ipc_km4, channel);
}

private:

__gshared uint[32] _messages;

extern(C) void IPC_INTRequest(uint ipc, ubyte channel);
