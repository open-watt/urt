// The filesystem window a board reserves in its SPI flash. The board's link defines
// __filesystem_start and __filesystem_end as physical offsets; without them, or when they do not
// fit the device found on the bus, there is no partition, and nothing is ever erased or programmed.
module urt.driver.ameba.flash;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.ameba.km0 : km0_park, km0_release;
import urt.driver.ameba.timer : mtime_read;
import urt.driver.flash : FlashPartition, FlashUse;
import urt.driver.irq : irq_critical;
import urt.driver.nor : NorWindow, nor_erase, nor_program;

nothrow @nogc:

package(urt):

bool partition(size_t index, out FlashPartition partition)
{
    NorWindow w;
    if (index || !window(w))
        return false;
    partition.address = w.start;
    partition.size = w.end - w.start;
    partition.erase_size = sector_size;
    partition.program_size = 1;
    partition.name = "filesystem";
    partition.use = FlashUse.filesystem;
    return true;
}

bool read(uint address, ubyte[] buffer)
{
    NorWindow w;
    if (!window(w) || !w.contains(address, buffer.length))
        return false;
    buffer[] = (cast(const(ubyte)*)(flash_base + address))[0 .. buffer.length];
    return true;
}

bool program(uint address, const(ubyte)[] data)
{
    NorWindow w;
    return window(w) && nor_program!(Rom, 256, 12, 4)(w, address, data);
}

bool erase(uint address, uint length)
{
    NorWindow w;
    return window(w) && nor_erase!Rom(w, sector_size, address, length);
}


private:

enum uint flash_base = 0x0800_0000;
enum uint sector_size = 4096;
enum uint erase_sector = 2;     // ROM FLASH_Erase type; 0 would erase the whole chip

extern(C) extern __gshared const ubyte __filesystem_start, __filesystem_end;

__gshared uint _size;

bool window(out NorWindow w)
{
    w = NorWindow(cast(uint)&__filesystem_start, cast(uint)&__filesystem_end);
    return w.valid(device_size(), sector_size);
}

// 2^n bytes from the JEDEC capacity code, read once KM0 can be parked.
uint device_size()
{
    if (_size)
        return _size;
    ubyte[3] id;
    {
        auto guard = irq_critical();
        if (!km0_park())
            return 0;
        FLASH_RxCmd(0x9f, id.length, id.ptr);
        km0_release();
    }
    if (id[2] >= 0x14 && id[2] <= 0x19)
        _size = 1u << id[2];
    return _size;
}

struct Rom
{
static nothrow @nogc:
    bool erase_sector(uint address)
        => rom_write(address, null, 0);

    bool program(uint address, const(ubyte)[] data)
        => rom_write(address, data.ptr, cast(ubyte)data.length);

    // Drop data-cache lines that may hold the old contents, if the data cache is on.
    void invalidate(uint address, uint length)
    {
        enum uint ccr = 0xE000_ED14, dcimvac = 0xE000_EF5C;
        if (!(volatileLoad(cast(uint*)ccr) & (1u << 16)))
            return;
        asm @nogc nothrow { "dsb sy" ::: "memory"; }
        for (uint line = (flash_base + address) & ~31u; line < flash_base + address + length; line += 32)
            volatileStore(cast(uint*)dcimvac, line);
        asm @nogc nothrow { "dsb sy; isb" ::: "memory"; }
    }
}

// Erases the sector at `address` when `data` is null, otherwise programs `length` bytes.
// KM0 may be finishing an earlier request, so a refused park is retried for up to 100 ms.
bool rom_write(uint address, const(ubyte)* data, ubyte length)
{
    immutable start = mtime_read();
    for (;;)
    {
        {
            auto guard = irq_critical();
            if (km0_park())
            {
                if (data)
                    FLASH_TxData12B(address, length, data);
                else
                    FLASH_Erase(erase_sector, address);
                km0_release();
                return true;
            }
        }
        if (mtime_read() - start >= 3277)
            return false;
    }
}

extern(C) void FLASH_RxCmd(ubyte cmd, uint length, ubyte* data);
extern(C) void FLASH_TxData12B(uint address, ubyte length, const(ubyte)* data);
extern(C) void FLASH_Erase(uint type, uint address);
