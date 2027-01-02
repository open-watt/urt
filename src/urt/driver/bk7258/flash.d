// The windows a board reserves in the SPI flash, for its filesystem and for an image the bootloader is to install.
// The board's link defines the start and end of each as physical offsets; without them, or when they do not fit
// the device, there is no partition.
// The WB5E protects the lower 4 MiB. The BW05S comes unprotected, so keep the windows above the application.
module urt.driver.bk7258.flash;

import urt.attribute : critical;
import urt.driver.bk7258 : cpu_hz, SysReg, reg_read, reg_write, sys_read, sys_write;
import urt.driver.flash : FlashPartition, FlashUse;
import urt.driver.irq : irq_critical;
import urt.driver.nor : NorWindow, nor_erase, nor_program;

nothrow @nogc:

package(urt):

bool partition(size_t index, out FlashPartition partition)
{
    foreach (Window which; Window.min .. cast(Window)(Window.max + 1))
    {
        NorWindow w;
        if (!window(which, w) || index--)
            continue;
        partition.address = w.start;
        partition.size = w.end - w.start;
        partition.erase_size = sector_size;
        partition.program_size = 1;
        partition.name = window_names[which];
        partition.use = window_uses[which];
        return true;
    }
    return false;
}

// By command: the memory map takes every 34th byte pair for a CRC, and faults where it does not match.
bool read(uint address, ubyte[] buffer)
{
    NorWindow w;
    if (!window_at(address, buffer.length, w))
        return false;
    while (buffer.length)
    {
        uint[transfer / 4] words = void;
        immutable uint lead = address % transfer;
        read_block(address - lead, words);
        immutable size_t take = buffer.length < transfer - lead ? buffer.length : transfer - lead;
        buffer[0 .. take] = (cast(const(ubyte)[])words[])[lead .. lead + take];
        buffer = buffer[take .. $];
        address += cast(uint)take;
    }
    return true;
}

bool program(uint address, const(ubyte)[] data)
{
    NorWindow w;
    return window_at(address, data.length, w) && nor_program!(Device, 256, transfer, transfer)(w, address, data);
}

bool erase(uint address, uint length)
{
    NorWindow w;
    return window_at(address, length, w) && nor_erase!Device(w, sector_size, address, length);
}

package(urt.driver.bk7258):

version (BK7239N) {}
else
{
    // A bootloader that keeps an update record protects the whole device after it installs an image. Go back to the
    // lower 4 MiB, while the bootloader's dual reads are still in place.
    void protection_restore()
    {
        enum uint gd25q64 = 0xc8_6517;
        enum uint block_protect = 0x1f << 2, lower_half = 0x0e << 2;
        enum uint status_field = 0xffff << 10;

        command(Command.read_id, 0);
        NorWindow record;
        if ((reg_read(Reg.id) & 0xff_ffff) != gd25q64 || !window(Window.record, record))
            return;
        command(Command.read_status, 0);
        immutable status = reg_read(Reg.state) & 0xff;
        if ((status & block_protect) != block_protect)
            return;
        reg_write(Reg.config, (reg_read(Reg.config) & ~status_field) | ((status & ~block_protect) | lower_half) << 10);
        command(Command.write_status, 0);
    }
}

// The bootloader leaves dual reads at 48 MHz. Every GigaDevice part the vendor lists runs quad reads at 80 MHz.
void fast_reads_enable()
{
    command(Command.read_id, 0);
    if ((reg_read(Reg.id) >> 16 & 0xff) != gigadevice || !quad_enabled())
        return;
    enum uint divider = 3 << 26, divide_by_6 = 1 << 26;
    _boot_clock = sys_read(SysReg.clock_div2);
    set_line_mode(LineMode.quad, (_boot_clock & ~divider) | divide_by_6);
    _quad = true;
}

// A core reset leaves the flash and its controller as they are, and the boot ROM cannot read in quad mode.
void reads_restore()
{
    if (_quad)
        set_line_mode(LineMode.dual, _boot_clock);
    _quad = false;
}


private:

enum uint sector_size = 4096;
enum uint transfer = 32;
version (BK7239N)
    enum uint lowest_window = 0x25_3000;    // the bootloader erases everything below this to install an image
else
    enum uint lowest_window = 0x40_0000;
enum uint gigadevice = 0xc8;

enum Reg : uint
{
    control = 0x4403_0010,
    data_in = 0x4403_0014,
    data_out = 0x4403_0018,
    id = 0x4403_0020,
    state = 0x4403_0024,
    config = 0x4403_0028,
    operation = 0x4403_0054,
}

enum Command : uint
{
    read_status = 3,
    write_status = 4,
    read = 5,
    read_status2 = 6,
    program = 12,
    erase_sector = 13,
    read_id = 20,
    end_continuous_read = 22,
}

enum LineMode : uint
{
    dual = 1 << 4,
    quad = 2 << 4,
}

enum Window : ubyte
{
    filesystem,
    update,
    record,
}

static immutable string[Window.max + 1] window_names = ["filesystem", "update", "update-record"];
static immutable FlashUse[Window.max + 1] window_uses = [FlashUse.filesystem, FlashUse.update, FlashUse.other];

extern(C) extern __gshared const ubyte __filesystem_start, __filesystem_end, __update_start, __update_end;
extern(C) extern __gshared const ubyte __update_record_start, __update_record_end;

__gshared bool _quad;
__gshared uint _boot_clock;

bool window(Window which, out NorWindow w)
{
    final switch (which)
    {
        case Window.filesystem:
            w = NorWindow(cast(uint)&__filesystem_start, cast(uint)&__filesystem_end);
            break;
        case Window.update:
            w = NorWindow(cast(uint)&__update_start, cast(uint)&__update_end);
            break;
        case Window.record:
            w = NorWindow(cast(uint)&__update_record_start, cast(uint)&__update_record_end);
            break;
    }
    return w.start >= lowest_window && w.valid(device_size(), sector_size);
}

bool window_at(uint address, size_t length, out NorWindow w)
{
    foreach (Window which; Window.min .. cast(Window)(Window.max + 1))
        if (window(which, w) && w.contains(address, length))
            return true;
    return false;
}

// 2^n bytes from the JEDEC capacity code of the identity startup read.
uint device_size()
{
    immutable capacity = reg_read(Reg.id) & 0xff;
    return capacity >= 0x14 && capacity <= 0x18 ? 1u << capacity : 0;
}

void read_block(uint address, ref uint[transfer / 4] words)
{
    auto guard = irq_critical();
    command(Command.read, address);
    foreach (ref word; words)
        word = reg_read(Reg.data_out);
}

struct Device
{
static nothrow @nogc:
    bool erase_sector(uint address)
    {
        {
            auto guard = irq_critical();
            change(Command.erase_sector, address);
        }
        // BUSY clears even when the device refuses a protected sector.
        uint[transfer / 4] words = void;
        for (uint i = 0; i < sector_size; i += transfer)
        {
            read_block(address + i, words);
            foreach (word; words)
                if (word != uint.max)
                    return false;
        }
        return true;
    }

    bool program(uint address, const(ubyte)[] data)
    {
        assert(address % transfer == 0 && data.length == transfer);
        uint[transfer / 4] expected = void, actual = void;
        read_block(address, expected);
        {
            auto guard = irq_critical();
            wait_idle();
            for (size_t i = 0; i < transfer; i += 4)
            {
                immutable word = data[i] | data[i + 1] << 8 | data[i + 2] << 16 | uint(data[i + 3]) << 24;
                // NOR programming only clears bits, including in a partly occupied block.
                expected[i / 4] &= word;
                reg_write(Reg.data_in, word);
            }
            change(Command.program, address);
        }
        read_block(address, actual);
        return actual == expected;
    }

    // The window is only ever read by command, which no cache holds.
    void invalidate(uint, uint) {}
}

bool quad_enabled()
{
    command(Command.read_status2, 0);
    return (reg_read(Reg.state) & 2) != 0;
}

// Keep the command and its waits in SRAM even when called from flash.
pragma(inline, false):

// The vendor changes the device only from dual mode.
@critical void change(uint operation, uint address)
{
    immutable clock = sys_read(SysReg.clock_div2);
    if (_quad)
        set_line_mode(LineMode.dual, clock);
    command(operation, address);
    if (_quad)
        set_line_mode(LineMode.quad, clock);
}

// From SRAM: no instruction fetch may reach the flash while the device and the controller disagree on the mode.
@critical void set_line_mode(LineMode mode, uint clock)
{
    enum uint mode_mask = 0x1f << 4, continuous_mask = 0xff << 22, continuous = 0xa0 << 22;

    wait_idle();
    reg_write(Reg.config, reg_read(Reg.config) & ~mode_mask);
    command(Command.end_continuous_read, 0);
    reg_write(Reg.state, (reg_read(Reg.state) & ~continuous_mask) | continuous);
    sys_write(SysReg.clock_div2, clock);
    reg_write(Reg.config, reg_read(Reg.config) | mode);
    asm nothrow @nogc { "dsb sy; isb" ::: "memory"; }
}

@critical void command(uint operation, uint address)
{
    enum uint start = 1 << 29;

    wait_idle();
    reg_write(Reg.operation, operation << 24 | address);
    reg_write(Reg.control, reg_read(Reg.control) | start);
    wait_idle();
}

@critical void wait_idle()
{
    import urt.driver.bk7258.reset : flash_timeout_reset;

    enum uint cycle_counter = 0xe000_1004;
    immutable start = reg_read(cycle_counter);
    while (reg_read(Reg.control) >> 31)
        if (reg_read(cycle_counter) - start >= cpu_hz)
            flash_timeout_reset();
}
