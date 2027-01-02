// A flash chip that holds only the update window, and counts what is done to it.
module urt.driver.flash;

nothrow @nogc:

enum FlashUse : ubyte
{
    other,
    bootloader,
    application,
    update,
    filesystem,
}

enum FlashAttributes : ubyte
{
    none = 0,
    encrypted = 1,
    read_only = 2,
}

struct FlashPartition
{
    uint address, size, erase_size;
    const(char)[] name;
    ushort program_size;
    FlashUse use;
    FlashAttributes attributes;
}

version (BK7231N)
    enum uint window_start = 0x12A000, window_end = 0x1D0000;
else version (BK7238)
    enum uint window_start = 0x132000, window_end = 0x1D0000;
else
    enum uint window_start = 0x253000, window_end = 0x37C000;

__gshared ubyte[window_end - window_start] window;
__gshared uint programs, erases;

bool find_flash_partition(FlashUse use, out FlashPartition partition)
{
    if (use != FlashUse.update)
        return false;
    partition = FlashPartition(window_start, window_end - window_start, 4096, "update", 1, FlashUse.update);
    return true;
}

bool flash_program(ref const FlashPartition partition, size_t offset, const(ubyte)[] data)
{
    assert(partition.address == window_start && offset + data.length <= window.length);
    ++programs;
    foreach (i, b; data)
        window[offset + i] &= b;
    return true;
}

bool flash_erase(ref const FlashPartition partition, size_t offset, size_t length)
{
    assert(partition.address == window_start && offset + length <= window.length && !((offset | length) & 4095));
    ++erases;
    window[offset .. offset + length] = 0xFF;
    return true;
}
