module urt.driver.ipq6010.edma;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

// The IPQ60xx bootloader programs EDMA for 8-byte descriptors with
// metadata in the DMA buffer. See ipq6018_edma.h in gl-inet/uboot-ipq60xx.
enum size_t metadata_size = 32;
enum size_t max_frame_size = 1518;

struct Descriptor
{
    uint address;
    uint flags;
}

static assert(Descriptor.sizeof == 8);
static assert(Descriptor.flags.offsetof == 4);

// The caller owns this DMA buffer and holds it until TX completion.
bool prepare_tx(ref Descriptor descriptor, scope ubyte[] buffer, uint address, uint port, scope const(ubyte)[] frame)
{
    if (port > 5 || frame.length < 14 || frame.length > max_frame_size || buffer.length < metadata_size + frame.length || !address)
        return false;

    prepare_preheader(buffer, address);
    if (port == 0)
        buffer[5] = physical_port >> 8; // Inject at CPU ingress for switch forwarding.
    else
    {
        buffer[6] = cast(ubyte)port;
        buffer[7] = physical_port >> 8;
    }
    foreach (i, byte_value; frame)
        buffer[metadata_size + i] = byte_value;
    descriptor.address = address;
    descriptor.flags = preheader_present | (cast(uint)metadata_size << data_offset_shift) | cast(uint)frame.length;
    return true;
}

bool prepare_rx(ref Descriptor descriptor, scope ubyte[] buffer, uint address)
{
    if (buffer.length < metadata_size + max_frame_size || buffer.length > rx_length_mask || !address)
        return false;

    prepare_preheader(buffer, address);
    descriptor.address = address;
    descriptor.flags = cast(uint)buffer.length;
    return true;
}

// Pass the DMA address and size of an outstanding RX buffer, never a pointer
// constructed from a completion descriptor supplied by the engine.
bool completed_rx(const ref Descriptor completion, scope const(ubyte)[] buffer, uint expected_address, out uint port, out size_t frame_size)
{
    if (!expected_address || (completion.address && completion.address != expected_address) || buffer.length < metadata_size)
        return false;

    immutable source_port = rx_source_port(buffer);
    // EDMA includes the four-byte FCS in the received length.
    enum fcs_size = 4;
    immutable packet = completion.flags & rx_length_mask;
    if (packet < 14 + fcs_size || packet > buffer.length - metadata_size)
        return false;
    immutable received = packet - fcs_size;
    if (!source_port || received > max_frame_size)
        return false;

    port = source_port;
    frame_size = received;
    return true;
}

private uint rx_source_port(scope const(ubyte)[] buffer)
{
    immutable source = (cast(uint)buffer[5] << 8) | buffer[4];
    immutable port = source & port_mask;
    return (source & port_type_mask) == physical_port && port >= 1 && port <= 5 ? port : 0;
}

private:

void prepare_preheader(scope ubyte[] buffer, uint address)
{
    // RouterBOOT's opaque return mode echoes this word in the completion.
    foreach (i; 0 .. uint.sizeof)
        volatileStore(&buffer[i], cast(ubyte)(address >> (i * 8)));
    foreach (i; uint.sizeof .. metadata_size)
        volatileStore(&buffer[i], cast(ubyte)0);
}

enum uint port_mask = 0x0fff;
enum uint port_type_mask = 0xf000;
enum uint physical_port = 0x2000;
enum uint rx_length_mask = 0x3fff;
enum uint data_offset_shift = 16;
enum uint preheader_present = 1 << 29;

unittest
{
    ubyte[2048] buffer;
    Descriptor descriptor;
    enum uint address = 0x0112_4000;
    assert(prepare_rx(descriptor, buffer[], address));
    assert(descriptor.address == address && descriptor.flags == buffer.length);
    assert(buffer[0 .. 8] == [0, 0x40, 0x12, 1, 0, 0, 0, 0]);

    const ubyte[14] frame = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 8, 0];
    assert(prepare_tx(descriptor, buffer[], address, 5, frame[]));
    assert(buffer[0 .. 8] == [0, 0x40, 0x12, 1, 0, 0, 5, 0x20]);
    assert(buffer[32 .. 46] == frame[]);
    assert(descriptor.flags == 0x2020_000e);
    assert(prepare_tx(descriptor, buffer[], address, 0, frame[]));
    assert(buffer[4 .. 8] == [0, 0x20, 0, 0]);
    assert(!prepare_tx(descriptor, buffer[], address, 6, frame[]));
    assert(!prepare_tx(descriptor, buffer[0 .. 44], address, 5, frame[]));

    buffer[4] = 3;
    buffer[5] = 0x20;
    descriptor.flags = 1522;
    uint port;
    size_t length;
    assert(completed_rx(descriptor, buffer[], address, port, length));
    assert(port == 3 && length == 1518);
    descriptor.address = 0;
    assert(completed_rx(descriptor, buffer[], address, port, length));
    descriptor.address = address;
    assert(!completed_rx(descriptor, buffer[], address + 64, port, length));
    descriptor.flags = 1523;
    assert(!completed_rx(descriptor, buffer[], address, port, length));
    descriptor.flags = 1522;
    assert(!completed_rx(descriptor, buffer[0 .. 64], address, port, length));
    buffer[5] = 0x10;
    assert(!completed_rx(descriptor, buffer[], address, port, length));
}
