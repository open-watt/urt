// The core executes in place from this flash, so each bootrom operation runs from SRAM with interrupts off while XIP is down.
module urt.driver.rp2350.flash;

version (RP2350):

import urt.attribute : critical, noinline;
import urt.driver.flash : FlashPartition, FlashUse;
import urt.driver.irq : irq_disable, irq_enable;
import urt.driver.rp2350.bootrom : rom_code, rom_func_lookup;

nothrow @nogc:

package(urt):

bool partition(size_t index, out FlashPartition partition)
{
    immutable uint app_end = cast(uint)(cast(size_t)&_flash_app_end - xip_base);
    if (index == 0)
    {
        partition.size = app_end;
        partition.name = "application";
        partition.use = FlashUse.application;
    }
    else if (index == 1 && app_end < flash_size && app_end % sector_size == 0)
    {
        partition.address = app_end;
        partition.size = flash_size - app_end;
        partition.name = "filesystem";
        partition.use = FlashUse.filesystem;
    }
    else
        return false;
    partition.erase_size = sector_size;
    partition.program_size = page_size;
    return true;
}

bool read(uint address, ubyte[] buffer)
{
    buffer[] = (cast(const(ubyte)*)(xip_untranslated + address))[0 .. buffer.length];
    return true;
}

bool program(uint address, const(ubyte)[] data)
{
    align(4) ubyte[page_size] page = void;
    for (; data.length; data = data[page_size .. $], address += page_size)
    {
        page[] = data[0 .. page_size];
        if (!run(address, page.ptr))
            return false;
    }
    return true;
}

bool erase(uint address, uint length)
{
    for (immutable uint end = address + length; address < end; address += sector_size)
    {
        if (!run(address, null))
            return false;
    }
    return true;
}


private:

enum uint sector_size = 4096;
enum uint page_size = 256;
enum uint flash_size = 4 << 20;
enum ubyte sector_erase_cmd = 0x20;

enum size_t xip_base = 0x1000_0000;
enum size_t xip_untranslated = 0x1C00_0000;
enum size_t bootram_base = 0x400E_0000;

alias VoidFn = extern(C) void function() nothrow @nogc;
alias EraseFn = extern(C) void function(uint address, size_t count, uint block_size, ubyte block_cmd) nothrow @nogc;
alias ProgramFn = extern(C) void function(uint address, const(ubyte)* data, size_t count) nothrow @nogc;

struct Rom
{
    VoidFn connect_internal_flash;
    VoidFn exit_xip;
    EraseFn range_erase;
    ProgramFn range_program;
    VoidFn flush_cache;
}

__gshared Rom rom;

// The bootrom leaves its XIP setup stub in boot RAM; it is copied out before the bootrom runs again.
__gshared uint[64] xip_setup;

extern (C) extern __gshared immutable ubyte _flash_app_end;

bool run(uint address, const(ubyte)* page)
{
    if (!rom.flush_cache)
    {
        rom.connect_internal_flash = cast(VoidFn)rom_func_lookup(rom_code('I', 'F'));
        rom.exit_xip = cast(VoidFn)rom_func_lookup(rom_code('E', 'X'));
        rom.range_erase = cast(EraseFn)rom_func_lookup(rom_code('R', 'E'));
        rom.range_program = cast(ProgramFn)rom_func_lookup(rom_code('R', 'P'));
        rom.flush_cache = cast(VoidFn)rom_func_lookup(rom_code('F', 'C'));
    }
    if (!rom.connect_internal_flash || !rom.exit_xip || !rom.range_erase || !rom.range_program || !rom.flush_cache)
        return false;

    xip_setup[] = (cast(const(uint)*)bootram_base)[0 .. xip_setup.length];
    immutable bool enabled = irq_disable();
    rom_op(address, page);
    if (enabled)
        irq_enable();
    return true;
}

@critical @noinline void rom_op(uint address, const(ubyte)* page)
{
    rom.connect_internal_flash();
    rom.exit_xip();
    if (page)
        rom.range_program(address, page, page_size);
    else
        rom.range_erase(address, sector_size, sector_size, sector_erase_cmd);
    rom.flush_cache();
    (cast(VoidFn)(cast(size_t)xip_setup.ptr | 1))();
}
