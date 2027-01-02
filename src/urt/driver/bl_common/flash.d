// Access to the SPI flash the MCU core executes from. Each operation runs from RAM with interrupts off while the controller is taken from the instruction bus.
module urt.driver.bl_common.flash;

version (BL808_M0)
    version = McuFlash;
else version (BL618)
    version = McuFlash;

version (McuFlash):

import core.volatile;
import urt.attribute : critical;
import urt.crc : Algorithm, calculate_crc;
import urt.driver.flash : FlashPartition, FlashUse;
import urt.driver.timer : mtime_freq_hz;
import urt.endian : littleEndianToNative;

nothrow @nogc:

package(urt):

bool partition(size_t index, out FlashPartition partition)
{
    align(4) ubyte[table_size][2] tables = void;
    immutable bool valid0 = read_table(partition_tables[0], tables[0]);
    immutable bool valid1 = read_table(partition_tables[1], tables[1]);
    if (!valid0 && !valid1)
        return false;
    const(ubyte)[] table = valid0 && (!valid1 || table_age(tables[0]) >= table_age(tables[1])) ? tables[0][] : tables[1][];
    if (index >= table_count(table))
        return false;

    const(ubyte)[] entry = table[16 + index * entry_size .. 16 + (index + 1) * entry_size];
    immutable uint active = entry[2];
    if (active > 1)
        return false;
    partition.address = littleEndianToNative!uint(entry[12 + active * 4 .. $][0 .. 4]);
    partition.size = littleEndianToNative!uint(entry[20 + active * 4 .. $][0 .. 4]);
    partition.erase_size = sector_size;
    partition.program_size = 1;
    partition.name = cast(const(char)[])entry[3 .. 12];
    partition.use = entry[0] == 0 ? FlashUse.application : entry[0] == 5 ? FlashUse.filesystem : entry[0] == 16 ? FlashUse.bootloader : FlashUse.other;
    return true;
}

bool read(uint address, ubyte[] buffer)
    => by_page(Op.read, address, buffer);

bool program(uint address, const(ubyte)[] data)
    => by_page(Op.program, address, cast(ubyte[])data);

bool erase(uint address, uint length)
{
    if ((address | length) % sector_size)
        return false;
    for (immutable uint end = address + length; address < end; address += sector_size)
    {
        if (!run(Op.erase, address, null, sector_size))
            return false;
    }
    return true;
}

/// Runs the flash at 80 MHz from the PLL. The boot header may leave it on the 40 MHz crystal. This runs from RAM because
/// the flash cannot be read while its clock changes, so it must not be inlined into a caller that runs from flash.
pragma(inline, false)
@critical void flash_clock_80m()
{
    enum uint flash_config = 0x2000_0170, clock_enable = 1 << 11, clock_select = 3 << 12, mux_pll_80m = 1 << 12, divider = 7 << 8;

    // let an instruction fetch already in flight finish, which takes up to 2.4 us at 40 MHz
    uint start, clock;
    asm nothrow @nogc { "rdcycle %0" : "=r" (start); }
    do
        asm nothrow @nogc { "rdcycle %0" : "=r" (clock); }
    while (clock - start < 5 * cpu_mhz);

    uint config = volatileLoad(cast(uint*)flash_config) & ~clock_enable;
    volatileStore(cast(uint*)flash_config, config);
    config = config & ~(clock_select | divider) | mux_pll_80m;
    volatileStore(cast(uint*)flash_config, config);
    volatileStore(cast(uint*)flash_config, config | clock_enable);
}


private:

enum uint cpu_mhz = 320;
static immutable uint[2] partition_tables = [ 0xE000, 0xF000 ];
enum uint sector_size = 4096;
enum uint partition_max = 16;
enum uint entry_size = 36;
enum uint table_size = 16 + partition_max * entry_size + 4;

// A header {magic, version, count, age, crc of the 12 before it}, the entries, then their crc.
bool read_table(uint address, ref ubyte[table_size] table)
{
    if (!read(address, table[]) || cast(const(char)[])table[0 .. 4] != "BFPT")
        return false;
    immutable uint count = table_count(table[]);
    if (count > partition_max)
        return false;
    immutable uint entries_end = 16 + count * entry_size;
    return littleEndianToNative!uint(table[12 .. 16]) == calculate_crc!(Algorithm.crc32_iso_hdlc)(table[0 .. 12]) && littleEndianToNative!uint(table[entries_end .. $][0 .. 4]) == calculate_crc!(Algorithm.crc32_iso_hdlc)(table[16 .. entries_end]);
}

uint table_count(const(ubyte)[] table)
    => littleEndianToNative!ushort(table[6 .. 8]);

uint table_age(const(ubyte)[] table)
    => littleEndianToNative!uint(table[8 .. 12]);

enum uint sf_ctrl = 0x2000_B000;
enum uint sf_buffer = 0x2000_B600;
enum uint buffer_size = 256;
enum uint page_size = 256;

enum uint ctrl_1 = 0x04, sahb_0 = 0x08, sahb_1 = 0x0C, sahb_2 = 0x10, iahb_0 = 0x14, iahb_1 = 0x18, image_offset = 0xA0;
enum uint owner_iahb = 1 << 28, ahb2sif_en = 1 << 30;
enum uint if_busy = 1 << 0, trigger = 1 << 1, rw_write = 1 << 23;
enum uint data_en = 1 << 24, dummy_en = 1 << 25, addr_en = 1 << 26, cmd_en = 1 << 27;
enum uint spi_mode = 7 << 28, quad_out = 2 << 28, quad_io = 4 << 28;
enum uint xip_frame = 0xFu << 28 | addr_en | dummy_en | 7 << 17 | 0x1F << 12;

enum ubyte cmd_write_enable = 0x06, cmd_read_status = 0x05, cmd_page_program = 0x02;
enum ubyte cmd_sector_erase = 0x20, cmd_fast_read = 0x0B, cmd_burst_wrap = 0x77, cmd_dual_io_read = 0xBB, cmd_quad_io_read = 0xEB;
enum ubyte status_busy = 1 << 0, status_write_enabled = 1 << 1;

// the instruction bus fills cache lines with 32-byte wrapped reads; commands need wrap off
enum uint wrap_off = 0xF0, wrap_32 = 0x40;

enum uint program_us = 10_000, erase_us = 1_000_000, transfer_us = 1_000;

enum Op : ubyte { read, program, erase }

bool by_page(Op op, uint address, ubyte[] data)
{
    while (data.length)
    {
        immutable uint n = page_size - address % page_size < data.length ? page_size - address % page_size : cast(uint)data.length;
        if (!run(op, address, data.ptr, n))
            return false;
        address += n;
        data = data[n .. $];
    }
    return true;
}

@critical bool run(Op op, uint address, ubyte* data, uint length)
{
    uint mstatus;
    asm nothrow @nogc { "csrrci %0, mstatus, 8" : "=r" (mstatus); }

    // let an instruction fetch already in flight finish before the bus changes hands
    for (immutable uint start = now(); now() - start < mtime_freq_hz / 1_000_000;) {}
    bool ok = idle();
    immutable uint offset = reg(image_offset);
    immutable uint xip = reg(iahb_0);
    immutable bool quad = (xip & spi_mode) == quad_out || (xip & spi_mode) == quad_io;
    immutable bool continuous = (xip & (cmd_en | addr_en)) == addr_en;
    if (ok)
    {
        set_reg(ctrl_1, reg(ctrl_1) & ~(owner_iahb | ahb2sif_en));
        if (continuous)
            command(uint.max, frame(3, 0, 0));
        if (quad)
            burst_wrap(wrap_off);
        set_reg(image_offset, 0);

        if (op == Op.read)
            ok = read_pages(address, data, length);
        else if (op == Op.program)
            ok = program_pages(address, data, length);
        else
            ok = erase_sectors(address, length);

        set_reg(image_offset, offset);
        if (quad)
            burst_wrap(wrap_32);
        if (continuous)
            command(((xip & spi_mode) == quad_io ? cmd_quad_io_read : cmd_dual_io_read) << 24, (xip & xip_frame) | cmd_en | data_en | 3 << 2, reg(iahb_1) << 24);
        idle();
        set_reg(ctrl_1, reg(ctrl_1) | owner_iahb | ahb2sif_en);
    }

    if (mstatus & 8)
        asm nothrow @nogc { "csrsi mstatus, 8"; }
    return ok;
}

@critical bool read_pages(uint address, ubyte* data, uint length)
{
    while (length)
    {
        immutable uint n = length < buffer_size ? length : buffer_size;
        if (!command(cmd_fast_read << 24 | address, frame(3, 1, (n + 3) & ~3u)))
            return false;
        from_buffer(data, n);
        address += n;
        data += n;
        length -= n;
    }
    return true;
}

@critical bool program_pages(uint address, const(ubyte)* data, uint length)
{
    while (length)
    {
        uint n = page_size - (address & (page_size - 1));
        n = n < length ? n : length;
        if (!write_enable())
            return false;
        to_buffer(data, n);
        if (!command(cmd_page_program << 24 | address, frame(3, 0, n) | rw_write) || !ready(program_us))
            return false;
        address += n;
        data += n;
        length -= n;
    }
    return true;
}

@critical bool erase_sectors(uint address, uint length)
{
    for (uint end = address + length; address < end; address += sector_size)
    {
        if (!write_enable() || !command(cmd_sector_erase << 24 | address, frame(3, 0, 0)) || !ready(erase_us))
            return false;
    }
    return true;
}

@critical bool write_enable()
    => command(cmd_write_enable << 24, frame(0, 0, 0)) && (status() & status_write_enabled) != 0;

@critical ubyte status()
{
    if (!command(cmd_read_status << 24, frame(0, 0, 1)))
        return status_busy;
    return cast(ubyte)volatileLoad(cast(uint*)sf_buffer);
}

@critical bool ready(uint limit_us)
{
    immutable uint start = now();
    while (status() & status_busy)
    {
        if (now() - start > limit_us * (mtime_freq_hz / 1_000_000))
            return false;
    }
    return true;
}

@critical void burst_wrap(uint wrap)
{
    volatileStore(cast(uint*)sf_buffer, wrap);
    command(cmd_burst_wrap << 24, frame(0, 3, 1) | quad_io | rw_write);
}

// Field counts are bytes on the lines the mode selects, each stored less one.
@critical uint frame(uint addr_bytes, uint dummy_bytes, uint data_bytes)
    => cmd_en
     | (addr_bytes ? addr_en | (addr_bytes - 1) << 17 : 0)
     | (dummy_bytes ? dummy_en | (dummy_bytes - 1) << 12 : 0)
     | (data_bytes ? data_en | (data_bytes - 1) << 2 : 0);

@critical bool command(uint word, uint frame, uint tail = 0)
{
    if (!idle())
        return false;
    set_reg(sahb_0, reg(sahb_0) & ~trigger);
    set_reg(sahb_1, word);
    set_reg(sahb_2, tail);
    set_reg(sahb_0, frame);
    set_reg(sahb_0, frame | trigger);
    return idle();
}

@critical bool idle()
{
    immutable uint start = now();
    while (reg(sahb_0) & if_busy)
    {
        if (now() - start > transfer_us * (mtime_freq_hz / 1_000_000))
            return false;
    }
    return true;
}

// The controller's buffer is taken a word at a time; the caller's bytes may sit at any alignment.
@critical void to_buffer(const(ubyte)* data, uint length)
{
    for (uint i = 0; i < length; i += 4)
    {
        uint word = 0;
        for (uint j = 0; j < 4 && i + j < length; ++j)
            word |= data[i + j] << (j * 8);
        volatileStore(cast(uint*)(sf_buffer + i), word);
    }
}

@critical void from_buffer(ubyte* data, uint length)
{
    for (uint i = 0; i < length; i += 4)
    {
        immutable uint word = volatileLoad(cast(uint*)(sf_buffer + i));
        for (uint j = 0; j < 4 && i + j < length; ++j)
            data[i + j] = cast(ubyte)(word >> (j * 8));
    }
}

pragma(inline, true) uint reg(uint offset)
    => volatileLoad(cast(uint*)(sf_ctrl + offset));

pragma(inline, true) void set_reg(uint offset, uint value)
{
    volatileStore(cast(uint*)(sf_ctrl + offset), value);
}

pragma(inline, true) uint now()
{
    uint t;
    asm nothrow @nogc { "rdtime %0" : "=r" (t); }
    return t;
}
