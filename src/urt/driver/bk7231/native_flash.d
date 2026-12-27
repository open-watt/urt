module urt.driver.bk7231.native_flash;

version (BK7238):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.flash : FlashPartition, FlashUse, FlashAttributes;
import urt.driver.irq : irq_critical;

nothrow @nogc:

package(urt):

// The stock loader calls the entire range up to 0x1E0000 download.
// Reserve the last 64 KiB for littlefs and never publish an image over it.
enum download = 0x132000;
enum storage = 0x1D0000;
enum factory = 0x1E0000;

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
    if (region.start < download || region.start >= factory)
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
    => change(address, data, data.length);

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
}

immutable Region[] layout = [
    Region("bootloader", FlashUse.bootloader, 0, 0x11000),
    Region("app", FlashUse.application, 0x11000, download),
    Region("download", FlashUse.update, download, storage),
    Region("storage", FlashUse.filesystem, storage, factory),
    Region("factory", FlashUse.other, factory, capacity),
];

enum base = 0x0080_3000;
enum busy = 1u << 31;
enum wp = 1u << 30;
enum start_op = 1u << 29;
enum protection = 0x407C;
enum protect_half = 0x0D << 2;

enum Op : uint { status = 3, read = 5, status2 = 6, write_status = 7, program = 12, erase = 13, id = 20 }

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

bool status(out uint value)
{
    if (!command(Op.status))
        return false;
    value = load(20) & 255;
    if (!command(Op.status2))
        return false;
    value |= (load(20) & 255) << 8;
    return true;
}

bool set_status(uint value)
{
    uint check;
    if (!ready())
        return false;
    immutable config = load(28);
    store(28, (config & ~(0xFFFFu << 10)) | (value << 10));
    bool ok = command(Op.write_status);
    store(28, config);
    return ok && status(check) && check == value;
}

__gshared bool writing, pending;
__gshared uint saved;

bool change(uint address, const(ubyte)[] data, uint length)
{
    if (address < download || address >= factory || length > (address < storage ? storage : factory) - address)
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
        // The protection bits and status width are specific to the P25Q16HB.
        if (!command(Op.id) || (load(16) & 0xFFFFFF) != 0x852015 || !restore() || !status(saved))
            return false;
        immutable target = (saved & ~protection) | protect_half;
        pending = saved != target;
        enabled = !pending || set_status(target);
    }
    bool ok = enabled && write_data(address, data, length);
    {
        auto guard = irq_critical();
        if (!restore() || !ok)
            return false;
    }
    ubyte[32] check = void;
    for (uint offset; offset < length; )
    {
        immutable n = length - offset < check.length ? length - offset : check.length;
        if (!read(address + offset, check[0 .. n]))
            return false;
        foreach (i; 0 .. n)
            if (check[i] != (data.length ? data[offset + i] : 0xFF))
                return false;
        offset += n;
    }
    return true;
}

bool restore()
{
    if (pending && !set_status(saved))
        return false;
    pending = false;
    return true;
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
            if (!command(Op.program, address & ~31u))
                return false;
        }
        data = data[n .. $];
        address += n;
    }
    return true;
}

unittest
{
    FlashPartition part;
    assert(partition(2, part) && part.address == download && part.address + part.size == storage);
    assert(partition(3, part) && part.address == storage && part.address + part.size == factory);
    assert(!erase(download - sector, sector) && !erase(factory, sector));
    assert(!erase(storage - sector, sector * 2) && !erase(storage, 1));
    ubyte[2] data;
    assert(!program(factory - 1, data[]));
}
