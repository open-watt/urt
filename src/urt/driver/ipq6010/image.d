// Qualcomm's split firmware images, per Linux's mdt_loader.c.
module urt.driver.ipq6010.image;

nothrow @nogc:

// A firmware image as Qualcomm splits it: the .mdt file, then the .bNN file of each segment that is loaded and has contents.
struct SplitImage
{
    const(ubyte)[] header;
    const(ubyte[])[] segments;
}

// `memory` is the memory from address `base` on.
bool load_image(ref const SplitImage image, ubyte[] memory, uint base)
{
    const h = image.header;
    if (h.length < 52 || read32(h, 0) != 0x464c_457f)
        return false;
    const count = read32(h, 44) & 0xffff;
    if (52 + count * 32 > h.length)
        return false;
    size_t next;
    foreach (i; 0 .. count)
    {
        const p = h[52 + i * 32 .. 52 + i * 32 + 32];
        const address = read32(p, 12), stored = read32(p, 16), size = read32(p, 20);
        if (read32(p, 0) != 1 || (read32(p, 24) >> 24 & 7) == 2 || !size)
            continue;
        if (address < base || address - base > memory.length || size > memory.length - (address - base) || stored > size)
            return false;
        auto target = memory[address - base .. address - base + size];
        if (stored)
        {
            if (next == image.segments.length || image.segments[next].length != stored)
                return false;
            target[0 .. stored] = image.segments[next++][];
        }
        target[stored .. $] = 0;
    }
    return next == image.segments.length;
}


private:

uint read32(const(ubyte)[] bytes, size_t at)
    => bytes[at] | bytes[at + 1] << 8 | bytes[at + 2] << 16 | bytes[at + 3] << 24;


unittest
{
    static void put(ubyte[] bytes, size_t at, uint value)
    {
        foreach (i; 0 .. 4)
            bytes[at + i] = cast(ubyte)(value >> i * 8);
    }

    ubyte[52 + 4 * 32] header = 0;
    put(header[], 0, 0x464c_457f);
    put(header[], 44, 4);
    static immutable uint[8][4] table = [
        [0, 0, 0, 0, 0x154, 0, 0x0700_0000, 0],
        [1, 0, 0, 0x1000, 8, 8, 0x0200_0000, 0],
        [1, 0, 0, 0x1004, 3, 6, 5, 0],
        [1, 0, 0, 0x100a, 0, 2, 6, 0],
    ];
    foreach (i, ref row; table)
    {
        foreach (j, value; row)
            put(header[], 52 + i * 32 + j * 4, value);
    }
    static immutable ubyte[3] code = [1, 2, 3];
    const(ubyte[])[1] segments = [code[]];
    ubyte[16] memory = 0xff;
    const image = SplitImage(header[], segments[]), missing = SplitImage(header[], null);
    assert(load_image(image, memory[], 0x1000));
    static immutable ubyte[16] expected = [255, 255, 255, 255, 1, 2, 3, 0, 0, 0, 0, 0, 255, 255, 255, 255];
    assert(memory == expected);
    assert(!load_image(image, memory[0 .. 11], 0x1000));
    assert(!load_image(missing, memory[], 0x1000));
    assert(!load_image(image, memory[], 0x1008));
}
