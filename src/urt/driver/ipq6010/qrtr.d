// Finds the radio's service on the other processor and carries messages to it, per Linux's af_qrtr.c and ns.c.
module urt.driver.ipq6010.qrtr;

import urt.endian : littleEndianToNative, nativeToLittleEndian;

nothrow @nogc:

enum PacketType : uint { data = 1, hello, bye, new_server, del_server, del_client, resume_tx }

struct Address
{
    uint node, port;
}

enum uint local_node = 1, local_port = 0x4000, control_port = 0xffff_fffe;
enum size_t header_length = 32, control_length = 20;

struct Packet
{
    uint type;
    Address from, to;
    bool confirm;
    const(ubyte)[] data;
}

bool parse_packet(const(ubyte)[] bytes, out Packet packet)
{
    if (bytes.length < 16)
        return false;
    size_t header, size;
    if (bytes[0] == 1)
    {
        if (bytes.length < header_length)
            return false;
        header = header_length;
        packet.type = word(bytes, 4);
        packet.from = Address(word(bytes, 8), word(bytes, 12));
        packet.confirm = word(bytes, 16) != 0;
        size = word(bytes, 20);
        packet.to = Address(word(bytes, 24), word(bytes, 28));
    }
    else if (bytes[0] == 3)
    {
        static uint port(uint value)
            => value == (control_port & 0xffff) ? control_port : value;

        header = 16 + bytes[3];
        packet.type = bytes[1];
        packet.confirm = (bytes[2] & 1) != 0;
        size = word(bytes, 4);
        const from = word(bytes, 8), to = word(bytes, 12);
        packet.from = Address(from & 0xffff, port(from >> 16));
        packet.to = Address(to & 0xffff, port(to >> 16));
    }
    else
        return false;
    if (header > bytes.length || size > bytes.length - header)
        return false;
    packet.data = bytes[header .. header + size];
    return packet.type == PacketType.data || size >= 4;
}

// Fills in the header in front of `length` bytes of contents, and returns the length of the whole packet.
size_t finish_packet(ubyte[] bytes, uint type, Address from, Address to, size_t length)
{
    const uint[8] words = [1, type, from.node, from.port, 0, cast(uint)length, to.node, to.port];
    put_words(bytes, words[]);
    const end = header_length + length, padded = (end + 3) & ~size_t(3);
    bytes[end .. padded] = 0;
    return padded;
}

size_t control_packet(ubyte[] bytes, uint type, Address from, Address to, const(uint)[] arguments)
{
    bytes[header_length .. header_length + control_length] = 0;
    put_words(bytes[header_length .. $], (&type)[0 .. 1]);
    put_words(bytes[header_length + 4 .. $], arguments);
    return finish_packet(bytes, type, from, to, control_length);
}

// A service the other side announces: its number and instance, then where it is.
bool parse_server(ref const Packet packet, out uint service, out uint instance, out Address address)
{
    if (packet.type != PacketType.new_server || packet.data.length < control_length)
        return false;
    service = word(packet.data, 4);
    instance = word(packet.data, 8);
    address = Address(word(packet.data, 12), word(packet.data, 16));
    return true;
}


private:

uint word(const(ubyte)[] bytes, size_t at)
    => littleEndianToNative!uint(bytes[at .. at + 4][0 .. 4]);

void put_words(ubyte[] bytes, const(uint)[] words)
{
    foreach (i, w; words)
        bytes[i * 4 .. i * 4 + 4] = nativeToLittleEndian(w);
}


unittest
{
    ubyte[64] bytes = 0xff;
    Packet packet;
    const uint[4] server = [0x45, 2, 7, 1];
    assert(control_packet(bytes[], PacketType.new_server, Address(7, control_port), Address(1, control_port), server[]) == 52);
    assert(parse_packet(bytes[0 .. 52], packet) && packet.type == PacketType.new_server && !packet.confirm);
    assert(packet.from == Address(7, control_port) && packet.to == Address(1, control_port));
    uint service, instance;
    Address address;
    assert(parse_server(packet, service, instance, address));
    assert(service == 0x45 && instance == 2 && address == Address(7, 1));
    assert(!parse_packet(bytes[0 .. 48], packet) && !parse_packet(bytes[0 .. 8], packet));

    bytes[header_length .. header_length + 5] = 9;
    assert(finish_packet(bytes[], PacketType.data, Address(1, 2), Address(7, 1), 5) == 40);
    assert(parse_packet(bytes[0 .. 40], packet) && packet.data.length == 5 && packet.data[4] == 9 && bytes[37 .. 40] == [0, 0, 0]);
    assert(!parse_server(packet, service, instance, address));

    static immutable ubyte[20] short_form = [3, 1, 1, 0, 4, 0, 0, 0, 7, 0, 0xfe, 0xff, 1, 0, 0, 0x40, 1, 2, 3, 4];
    assert(parse_packet(short_form[], packet) && packet.confirm && packet.data.length == 4);
    assert(packet.from == Address(7, control_port) && packet.to == Address(local_node, local_port));
}
