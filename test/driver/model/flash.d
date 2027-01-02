// A flash chip that holds only the update window and the BK7258's update record, and counts what is done to it.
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
else version (BK7239N)
    enum uint window_start = 0x253000, window_end = 0x37C000;
else
    enum uint window_start = 0x400000, window_end = 0x5C0000;
enum uint record_start = 0x7CB000, record_end = 0x7CD000;

__gshared ubyte[window_end - window_start] window;
__gshared ubyte[record_end - record_start] record;
__gshared bool has_record;
__gshared uint programs, erases;

bool find_flash_partition(FlashUse use, out FlashPartition partition)
{
    if (use != FlashUse.update)
        return false;
    partition = FlashPartition(window_start, window_end - window_start, 4096, "update", 1, FlashUse.update);
    return true;
}

bool find_flash_partition(const(char)[] name, out FlashPartition partition)
{
    if (!has_record || name != "update-record")
        return false;
    partition = FlashPartition(record_start, record_end - record_start, 4096, "update-record", 1, FlashUse.other);
    return true;
}

bool flash_program(ref const FlashPartition partition, size_t offset, const(ubyte)[] data)
{
    ubyte[] memory = contents(partition);
    assert(offset + data.length <= memory.length);
    ++programs;
    foreach (i, b; data)
        memory[offset + i] &= b;
    return true;
}

bool flash_erase(ref const FlashPartition partition, size_t offset, size_t length)
{
    ubyte[] memory = contents(partition);
    assert(offset + length <= memory.length && !((offset | length) & 4095));
    ++erases;
    memory[offset .. offset + length] = 0xFF;
    return true;
}


private:

ubyte[] contents(ref const FlashPartition partition)
{
    assert(partition.address == window_start || partition.address == record_start);
    return partition.address == window_start ? window[] : record[];
}
