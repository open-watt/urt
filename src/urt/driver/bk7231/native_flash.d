module urt.driver.bk7231.native_flash;

version (BekenNative):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.flash : FlashPartition, FlashUse, FlashAttributes;
import urt.driver.irq : irq_critical;

nothrow @nogc:

package(urt):

version (BK7231N)
{
    // The stock loader and Tuya's filesystem fix these addresses.
    enum download = 0x12A000;
    enum factory = 0x1D0000;
    enum storage = 0x1D2000;
}
else
{
    // The stock loader calls the entire range up to 0x1E0000 download.
    // Reserve the last 64 KiB for littlefs and never publish an image over it.
    enum download = 0x132000;
    enum storage = 0x1D0000;
    enum factory = 0x1E0000;
}

bool partition(size_t index, out FlashPartition part)
{
    if (index >= layout.length)
        return false;
    immutable region = layout[index];
    part.address = region.start;
    part.size = region.end - region.start;
    part.erase_size = sector;
    part.program_size = 1;
    part.use = region.use;
    part.name = region.name;
    if (!region.writable)
        part.attributes = FlashAttributes.read_only;
    return true;
}

bool read(uint address, ubyte[] buffer)
{
    if (address > capacity || buffer.length > capacity - address)
        return false;
    while (buffer.length)
    {
        uint[8] words = void;
        if (!read_line(address & ~31u, words))
            return false;
        immutable start = address & 31;
        immutable n = buffer.length < 32 - start ? buffer.length : 32 - start;
        buffer[0 .. n] = (cast(ubyte[])words[])[start .. start + n];
        address += n;
        buffer = buffer[n .. $];
    }
    return true;
}

bool program(uint address, const(ubyte)[] data)
    => change(address, data, cast(uint)data.length);

bool erase(uint address, uint length)
    => !((address | length) & (sector - 1)) && change(address, null, length);

private:

enum capacity = 0x200000;
enum sector = 4096;

struct Region
{
    string name;
    FlashUse use;
    uint start, end;

    bool writable() const pure nothrow @nogc
        => use == FlashUse.update || use == FlashUse.filesystem;
}

version (BK7231N) enum Region[] data = [
    Region("download", FlashUse.update, download, factory),
    Region("factory", FlashUse.other, factory, storage),
    Region("storage", FlashUse.filesystem, storage, 0x1EA000),
    Region("reserved", FlashUse.other, 0x1EA000, capacity),
];
else enum Region[] data = [
    Region("download", FlashUse.update, download, storage),
    Region("storage", FlashUse.filesystem, storage, factory),
    Region("factory", FlashUse.other, factory, capacity),
];

immutable Region[] layout = [
    Region("bootloader", FlashUse.bootloader, 0, 0x11000),
    Region("app", FlashUse.application, 0x11000, download),
] ~ data;

// Clearing the block protection down to `locked` opens the areas that hold updates and files.
// On 2 MiB chips that value still protects the first half.
struct Chip
{
    uint id;
    ushort protection, locked;

    bool two_bytes() const pure nothrow @nogc
        => protection > 0xFF;
}

immutable Chip[21] chips = [
    Chip(0x0B4015, 0x407C, 0x34),
    Chip(0x0B4016, 0x407C, 0),
    Chip(0x0E4016, 0x407C, 0),
    Chip(0x1C4116, 0x407C, 0),
    Chip(0x1C6116, 0x407C, 0),
    Chip(0x1C7015, 0x007C, 0x34),
    Chip(0x1C7016, 0x007C, 0),
    Chip(0x204016, 0x407C, 0),
    Chip(0x852015, 0x407C, 0x34),
    Chip(0x852016, 0x407C, 0),
    Chip(0x854215, 0x007C, 0x30),
    Chip(0x856015, 0x407C, 0x34),
    Chip(0xC22315, 0x003C, 0x28),
    Chip(0xC46015, 0x407C, 0x34),
    Chip(0xC84015, 0x407C, 0x34),
    Chip(0xC84016, 0x007C, 0),
    Chip(0xC86515, 0x407C, 0x34),
    Chip(0xC86516, 0x407C, 0),
    Chip(0xCD7115, 0x407C, 0x34),
    Chip(0xEB6015, 0x407C, 0x34),
    Chip(0xEF4016, 0x407C, 0),
];

const(Chip)* find_chip()
{
    if (!command(Op.id))
        return null;
    immutable id = load(16) & 0xFFFFFF;
    foreach (ref c; chips)
        if (c.id == id)
            return &c;
    return null;
}

bool writable(uint address, uint length) pure
{
    foreach (ref r; layout)
        if (r.writable && address >= r.start && address < r.end)
            return length <= r.end - address;
    return false;
}

enum base = 0x0080_3000;
enum busy = 1u << 31;
enum wp = 1u << 30;
enum start_op = 1u << 29;

enum Op : uint { status = 3, write_status_byte = 4, read = 5, status2 = 6, write_status = 7, program = 12, erase = 13, id = 20 }

uint load(uint offset)
    => volatileLoad(cast(uint*)(base + offset));

void store(uint offset, uint value)
    => volatileStore(cast(uint*)(base + offset), value);

bool ready()
{
    foreach (i; 0 .. 2_000_000)
        if (!(load(0) & busy))
            return true;
    return false;
}

bool command(Op op, uint address = 0)
{
    if (!ready())
        return false;
    store(0, wp | start_op | (op << 24) | address);
    return ready();
}

bool read_line(uint address, ref uint[8] words)
{
    auto guard = irq_critical();
    if (!command(Op.read, address))
        return false;
    foreach (ref word; words)
        word = load(8);
    return true;
}

bool status(out uint value, ref const Chip chip)
{
    if (!command(Op.status))
        return false;
    value = load(20) & 255;
    if (!chip.two_bytes)
        return true;
    if (!command(Op.status2))
        return false;
    value |= (load(20) & 255) << 8;
    return true;
}

bool set_status(uint value, ref const Chip chip)
{
    uint check;
    if (!ready())
        return false;
    immutable config = load(28);
    store(28, (config & ~(0xFFFFu << 10)) | (value << 10));
    bool ok = command(chip.two_bytes ? Op.write_status : Op.write_status_byte);
    store(28, config);
    return ok && status(check, chip) && check == value;
}

__gshared bool writing, pending;
__gshared uint saved;
__gshared const(Chip)* chip;

bool change(uint address, const(ubyte)[] data, uint length)
{
    if (!writable(address, length))
        return false;
    if (!length)
        return true;
    {
        auto guard = irq_critical();
        if (writing)
            return false;
        writing = true;
    }
    scope (exit) writing = false;
    bool enabled;
    {
        auto guard = irq_critical();
        if (!chip)
            chip = find_chip();
        if (!chip || !restore() || !status(saved, *chip))
            return false;
        immutable target = (saved & ~chip.protection) | chip.locked;
        pending = saved != target;
        enabled = !pending || set_status(target, *chip);
    }
    bool ok = enabled && write_data(address, data, length);
    {
        auto guard = irq_critical();
        if (!restore() || !ok)
            return false;
    }
    if (data.length)
        return true;
    ubyte[32] check = void;
    for (uint offset; offset < length; )
    {
        immutable n = length - offset < check.length ? length - offset : check.length;
        if (!read(address + offset, check[0 .. n]))
            return false;
        foreach (i; 0 .. n)
            if (check[i] != 0xFF)
                return false;
        offset += n;
    }
    return true;
}

bool restore()
{
    if (pending && !set_status(saved, *chip))
        return false;
    pending = false;
    return true;
}

void apply_program(ref uint[8] expected, ref const uint[8] words) pure
{
    foreach (i, word; words)
        expected[i] &= word;
}

bool write_data(uint address, const(ubyte)[] data, uint length)
{
    if (!data.length)
    {
        foreach (i; 0 .. length / sector)
        {
            auto guard = irq_critical();
            if (!command(Op.erase, address + i * sector))
                return false;
        }
        return true;
    }
    while (data.length)
    {
        immutable line = address & ~31u;
        uint[8] expected = void;
        if (!read_line(line, expected))
            return false;
        uint[8] words = uint.max;
        immutable start = address & 31;
        immutable n = data.length < 32 - start ? data.length : 32 - start;
        (cast(ubyte[])words[])[start .. start + n] = data[0 .. n];
        {
            auto guard = irq_critical();
            if (!ready())
                return false;
            foreach (word; words)
                store(4, word);
            if (!command(Op.program, line))
                return false;
        }
        // Programming can only clear bits. Check the untouched neighbours too.
        apply_program(expected, words);
        if (!read_line(line, words) || words != expected)
            return false;
        data = data[n .. $];
        address += n;
    }
    return true;
}

unittest
{
    FlashPartition part;
    uint end;
    foreach (i; 0 .. layout.length)
    {
        assert(partition(i, part) && part.address == end);
        end += part.size;
    }
    assert(end == capacity && !partition(layout.length, part));
    assert(!erase(download - sector, sector) && !erase(factory, sector));
    assert(!erase(storage - sector, sector * 2) && !erase(storage, 1));
    ubyte[2] data;
    assert(!program(factory - 1, data[]));
}

unittest
{
    uint[8] line = uint.max;
    auto bytes = cast(ubyte[])line[];
    bytes[2] = 0x55;
    bytes[5] = 0xAA;
    uint[8] words = uint.max;
    auto input = cast(ubyte[])words[];
    input[3 .. 5] = 0x0F;
    apply_program(line, words);
    input[3 .. 5] = 0xF0;
    apply_program(line, words);
    assert(bytes[2] == 0x55 && bytes[3] == 0 && bytes[4] == 0 && bytes[5] == 0xAA);
}
