// The boot NOR's commands, on chip select 0 of the SPI controller.
module urt.driver.mt7621.spi_nor;

import urt.driver.spi;
import urt.fibre : aborting, is_in_fibre, fibre_sleep = sleep;
import urt.system : thread_sleep = sleep;
import urt.time : Duration, get_time, msecs, usecs;

nothrow @nogc:

enum uint nor_sector_size = 0x1000;
enum uint nor_page_size = 256;

bool nor_read_id(ref ubyte[3] id)
{
    static immutable ubyte[1] cmd = [0x9F];
    return command(cmd[], id[]);
}

bool nor_status(out ubyte sr)
{
    static immutable ubyte[1] cmd = [0x05];
    return command(cmd[], (&sr)[0 .. 1]);
}

// The memory-mapped window must not be read while a command, erase or program is in flight.
bool nor_busy() => _busy != 0;

bool nor_read(uint addr, ubyte[] buf)
{
    immutable ubyte[4] cmd = [0x03, cast(ubyte)(addr >> 16), cast(ubyte)(addr >> 8), cast(ubyte)addr];
    return command(cmd[], buf);
}

bool nor_erase_sector(uint addr)
{
    assert((addr & (nor_sector_size - 1)) == 0);
    immutable ubyte[4] cmd = [0x20, cast(ubyte)(addr >> 16), cast(ubyte)(addr >> 8), cast(ubyte)addr];
    ++_busy;
    scope (exit) --_busy;
    return write_enable() && command(cmd[], null) && wait_ready(erase_max, 1.msecs);
}

// Pages that are already erased are skipped.
bool nor_program(uint addr, const(ubyte)[] data)
{
    ++_busy;
    scope (exit) --_busy;
    while (data.length)
    {
        immutable n = nor_page_size - (addr & (nor_page_size - 1)) < data.length ? nor_page_size - (addr & (nor_page_size - 1)) : data.length;
        bool blank = true;
        foreach (b; data[0 .. n])
            blank &= b == 0xFF;
        if (!blank)
        {
            immutable ubyte[4] cmd = [0x02, cast(ubyte)(addr >> 16), cast(ubyte)(addr >> 8), cast(ubyte)addr];
            ubyte[4 + nor_page_size] frame = void;
            frame[0 .. 4] = cmd;
            frame[4 .. 4 + n] = data[0 .. n];
            if (!write_enable() || !command(frame[0 .. 4 + n], null) || !wait_ready(program_max, 200.usecs))
                return false;
        }
        addr += n;
        data = data[n .. $];
    }
    return true;
}


private:

enum uint nor_hz = 20_000_000;

// The worst case of the common 4K-sector parts' datasheets.
enum Duration erase_max = 500.msecs;
enum Duration program_max = 5.msecs;

enum ubyte sr_wip = 1 << 0;
enum ubyte sr_wel = 1 << 1;

__gshared SpiBus _bus;
__gshared ubyte _busy;

bool write_enable()
{
    static immutable ubyte[1] wren = [0x06];
    ubyte sr;
    return command(wren[], null) && nor_status(sr) && (sr & sr_wel) != 0;
}

bool wait_ready(Duration limit, Duration interval)
{
    immutable deadline = get_time() + limit;
    for (;;)
    {
        ubyte sr;
        if (!nor_status(sr))
            return false;
        if ((sr & sr_wip) == 0)
            return true;
        if (get_time() >= deadline || aborting())
            return false;
        if (is_in_fibre())
            fibre_sleep(interval);
        else
            thread_sleep(interval);
    }
}

bool command(const(ubyte)[] cmd, ubyte[] rx)
{
    if (!_bus.is_open)
    {
        SpiBusConfig config;
        config.frequency = nor_hz;
        config.cs_line = 0;
        if (!spi_open(_bus, 0, config))
            return false;
    }
    SpiTransfer transfer;
    transfer.write_data = cmd;
    transfer.read_data = rx;
    ++_busy;
    scope (exit) --_busy;
    SpiOperation operation;
    return spi_submit(_bus, operation, transfer) && operation.state == SpiOperationState.complete;
}
