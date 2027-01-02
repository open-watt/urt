// Messages to the radio firmware about the data path, per Linux's ath11k dp_tx.c.
module urt.driver.ipq6010.htt;

nothrow @nogc:

enum HttEvent : ubyte { version_ = 0, peer_added = 30, peer_removed = 31 }

// Asks which version of these messages the firmware speaks. It answers with HttEvent.version_.
size_t ask_version(ubyte[] message)
{
    message[0 .. 4] = 0;
    return 4;
}

enum RadioRing : ubyte { refill = 0, errors = 7 }

// A ring between us and one radio, which the firmware sets up. Sizes count words, and addresses are physical.
struct RingDescription
{
    RadioRing ring;
    ubyte radio;
    uint memory, size, words;
    uint head, tail;
    uint batch, delay;      // entries and microseconds before an interrupt
    uint low;               // or an interrupt when fewer words than this are left to the hardware
}

size_t describe_ring(ref const RingDescription d, ubyte[] message)
{
    const ours = d.ring == RadioRing.refill;
    const uint[13] words = [
        (ours ? 1 : 0) << 24 | d.ring << 16 | (d.radio + 1) << 8 | 11,
        d.memory, 0,
        (ours ? 1 << 25 : 0) | d.words << 16 | d.size,
        d.head, 0,
        d.tail, 0,
        0, 0, 0,
        d.delay / 8 << 16 | d.batch * d.words,
        d.low,
    ];
    foreach (i, word; words)
    {
        foreach (j; 0 .. 4)
            message[i * 4 + j] = cast(ubyte)(word >> j * 8);
    }
    return words.sizeof;
}


unittest
{
    ubyte[52] message;
    const refill = RingDescription(RadioRing.refill, 1, 0x5020_0000, 4096, 2, 0x5030_0000, 0x5030_0004, 0, 500, 512);
    assert(describe_ring(refill, message[]) == 52);
    static immutable ubyte[16] start = [11, 2, 0, 1, 0, 0, 0x20, 0x50, 0, 0, 0, 0, 0, 0x10, 2, 2];
    static immutable ubyte[8] end = [0, 0, 62, 0, 0, 2, 0, 0];
    assert(message[0 .. 16] == start && message[44 .. 52] == end);
    const errors = RingDescription(RadioRing.errors, 0, 0x5020_0000, 8192, 8, 0, 0, 1, 256);
    describe_ring(errors, message[]);
    static immutable ubyte[4] first = [11, 1, 7, 0];
    assert(message[0 .. 4] == first && message[44] == 8 && message[46] == 32);
}
