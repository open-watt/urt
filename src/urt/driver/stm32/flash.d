// The linker script's FLASH region is the application; a board that ends it early on a uniform sector gets a filesystem past it.
// Code executing from a bank stalls while that bank programs or erases, so a long erase holds off interrupts too.
module urt.driver.stm32.flash;

version (STM32):

import urt.driver.flash : FlashPartition, FlashUse;
import urt.driver.stm32 : flash_size_kb, reg_read, reg_write, reg_set;
import urt.endian : littleEndianToNative;
import urt.util : max, min;

import core.volatile;

nothrow @nogc:

package(urt):

bool partition(size_t index, out FlashPartition partition)
{
    immutable Layout layout = flash_layout();
    if (index == 0)
    {
        partition.address = flash_base;
        partition.size = layout.app_end - flash_base;
        partition.name = "application";
        partition.use = FlashUse.application;
    }
    else if (index == 1 && layout.fs_start < layout.fs_end && layout.fs_start % layout.block == 0)
    {
        partition.address = layout.fs_start;
        partition.size = layout.fs_end - layout.fs_start;
        partition.name = "filesystem";
        partition.use = FlashUse.filesystem;
    }
    else
        return false;
    partition.erase_size = layout.block;
    partition.program_size = program_unit;
    return true;
}

bool read(uint address, ubyte[] buffer)
{
    buffer[] = (cast(const(ubyte)*)address)[0 .. buffer.length];
    return true;
}

bool program(uint address, const(ubyte)[] data)
{
    bool ok = true;
    for (uint i = 0; ok && i < data.length; i += program_unit)
    {
        immutable uint at = address + i;
        immutable ulong regs = bank_regs(at);
        begin(regs, cr_pg | psize_program);
        version (STM32H7)
            foreach (w; 0 .. program_unit / 4)
                volatileStore(cast(uint*)(at + w * 4), littleEndianToNative!uint(data[i + w * 4 .. $][0 .. 4]));
        else
            volatileStore(cast(ubyte*)at, data[i]);
        ok = finish(regs);
    }
    sync(address, data.length);
    return ok;
}

bool erase(uint address, uint length)
{
    bool ok = true;
    for (uint at = address, end = address + length; ok && at < end;)
    {
        immutable Sector sector = locate(at);
        begin(sector.regs, cr_ser | psize_erase | sector.number << snb_shift);
        reg_set(sector.regs + cr, cr_start);
        ok = finish(sector.regs);
        at += sector.size;
    }
    sync(address, length);
    return ok;
}


private:

enum uint flash_base = 0x0800_0000;

version (STM32H7)
{
    enum ulong flash_regs = 0x5200_2000;
    enum ulong bank_stride = 0x100;
    enum uint bank2_base = 0x0810_0000;
    enum uint sector_size = 128 * 1024;
    enum ushort program_unit = 32;

    enum uint keyr = 0x04, cr = 0x0C, sr = 0x10, ccr = 0x14;
    enum uint cr_lock = 1 << 0, cr_pg = 1 << 1, cr_ser = 1 << 2, cr_start = 1 << 7;
    enum uint psize_program = 2 << 4, psize_erase = 2 << 4;
    enum uint snb_shift = 8;
    enum uint sr_busy = 1 << 2;
    enum uint wrperr = 1 << 17, pgserr = 1 << 18, strberr = 1 << 19, incerr = 1 << 21, operr = 1 << 22;
    enum uint sr_errors = wrperr | pgserr | strberr | incerr | operr;
    enum uint sr_clear = 0x1FEF_0000;
}
else
{
    enum ulong flash_regs = 0x4002_3C00;
    enum ushort program_unit = 1;

    enum uint acr = 0x00, keyr = 0x04, sr = 0x0C, cr = 0x10, optcr = 0x14, ccr = sr;
    enum uint cr_pg = 1 << 0, cr_ser = 1 << 1, cr_start = 1 << 16, cr_lock = 1u << 31;
    enum uint psize_program = 0 << 8, psize_erase = 2 << 8;
    enum uint snb_shift = 3;
    enum uint sr_busy = 1 << 16;
    enum uint operr = 1 << 1, wrperr = 1 << 4, pgaerr = 1 << 5, pgperr = 1 << 6, pgserr = 1 << 7;
    enum uint sr_errors = operr | wrperr | pgaerr | pgperr | pgserr;
    enum uint sr_clear = sr_errors | 1;
}

enum uint key1 = 0x4567_0123, key2 = 0xCDEF_89AB;

struct Layout
{
    uint block, app_end, fs_start, fs_end;
}

struct Sector
{
    ulong regs;
    uint number, size;
}

extern(C) extern __gshared const ubyte _flash_app_end;

uint app_end()
    => cast(uint)&_flash_app_end;

Layout flash_layout()
{
    Layout layout;
    immutable uint size = flash_size_kb() * 1024;
    version (STM32H7)
    {
        immutable uint bank = size / 2;
        layout.block = sector_size;
        layout.app_end = app_end();
        layout.fs_start = max(layout.app_end, bank2_base);
        layout.fs_end = bank2_base + bank;
    }
    else
    {
        immutable uint unit = small_sector();
        layout.block = unit * 8;
        layout.app_end = layout.fs_start = app_end();
        layout.fs_end = flash_base + min(size, unit * 64);
    }
    return layout;
}

// Bank 1 of every supported part runs 4 small sectors, one of 4, then sectors of 8.
Sector locate(uint address)
{
    version (STM32H7)
    {
        immutable bool second = address >= bank2_base;
        return Sector(bank_regs(address), (address - (second ? bank2_base : flash_base)) / sector_size, sector_size);
    }
    else
    {
        immutable uint unit = small_sector();
        immutable uint offset = address - flash_base;
        if (offset < unit * 4)
            return Sector(flash_regs, offset / unit, unit);
        if (offset < unit * 8)
            return Sector(flash_regs, 4, unit * 4);
        return Sector(flash_regs, 4 + offset / (unit * 8), unit * 8);
    }
}

ulong bank_regs(uint address)
{
    version (STM32H7)
        return address >= bank2_base ? flash_regs + bank_stride : flash_regs;
    else
        return flash_regs;
}

version (STM32H7) {} else
{
    // F74x/F75x, and F76x/F77x in single-bank mode, double the sector sizes.
    uint small_sector()
    {
        version (STM32F7)
        {
            enum ulong dbgmcu_idcode = 0xE004_2000;
            enum uint ndbank = 1 << 29;
            immutable uint device = reg_read(dbgmcu_idcode) & 0xFFF;
            if (device == 0x449 || (device == 0x451 && (reg_read(flash_regs + optcr) & ndbank)))
                return 32 * 1024;
        }
        return 16 * 1024;
    }
}

void begin(ulong regs, uint bits)
{
    wait(regs);
    if (reg_read(regs + cr) & cr_lock)
    {
        reg_write(regs + keyr, key1);
        reg_write(regs + keyr, key2);
    }
    reg_write(regs + ccr, sr_clear);
    reg_write(regs + cr, bits);
    asm @nogc nothrow { "dsb sy" ::: "memory"; }
}

bool finish(ulong regs)
{
    asm @nogc nothrow { "dsb sy" ::: "memory"; }
    wait(regs);
    immutable bool ok = (reg_read(regs + sr) & sr_errors) == 0;
    reg_write(regs + cr, cr_lock);
    return ok;
}

void wait(ulong regs)
{
    while (reg_read(regs + sr) & sr_busy)
    {}
}

// The F4's ART caches can only be reset while disabled; the M7 D-cache holds flash as write-through lines.
void sync(uint address, size_t length)
{
    version (STM32F4)
    {
        enum uint icen = 1 << 9, dcen = 1 << 10, icrst = 1 << 11, dcrst = 1 << 12;
        immutable uint saved = reg_read(flash_regs + acr);
        immutable uint off = saved & ~(icen | dcen);
        reg_write(flash_regs + acr, off);
        reg_write(flash_regs + acr, off | icrst | dcrst);
        reg_write(flash_regs + acr, off);
        reg_write(flash_regs + acr, saved);
    }
    else
    {
        enum ulong scb_dcimvac = 0xE000_EF5C;
        asm @nogc nothrow { "dsb sy" ::: "memory"; }
        for (uint line = address & ~31u, end = address + length; line < end; line += 32)
            reg_write(scb_dcimvac, line);
        asm @nogc nothrow { "dsb sy"; "isb" ::: "memory"; }
    }
}
