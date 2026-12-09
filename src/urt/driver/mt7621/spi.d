// The SoC's SPI master, half-duplex PIO through its "more buffer" mode, on the fixed pins RouterBOOT sets up. The controller has no
// interrupt (mt7621.dtsi gives it none; spi-mt7621.c polls), so a transfer runs inside spi_submit and yields a calling fibre between
// busy checks. The memory-mapped NOR window at 0x1FC00000 reads through the same controller: it must not be read while a transfer runs.
module urt.driver.mt7621.spi;

import urt.atomic : MemoryOrder, atomicExchange, atomicStore;
import urt.driver.mt7621 : cpu_hz, mmio_read, mmio_write, sysc_rstctrl, sysctl_base;
import urt.driver.spi : SpiBus, SpiBusConfig, SpiCallbackContext, SpiError, SpiMode, SpiOperation, SpiTransfer, spi_complete;
import urt.fibre : aborting, is_in_fibre, yield;
import urt.result : Result, InternalResult;
import urt.time : get_time, nsecs, usecs;

nothrow @nogc:

enum uint num_spi = 1;
enum size_t spi_max_transfer = size_t.max;

uint spi_count() => num_spi;

// Linux: only mode 0 shifts correctly on this controller.
bool spi_hw_open(ref SpiBus bus, uint, ref const SpiBusConfig config)
{
    if (config.mode != SpiMode.mode0 || config.cs_line >= num_cs || config.cs_gpio != ubyte.max || config.sck_gpio != ubyte.max || config.mosi_gpio != ubyte.max || config.miso_gpio != ubyte.max)
        return false;
    immutable bus_hz = cpu_hz / 4;
    uint rate = (bus_hz + config.frequency - 1) / config.frequency;
    if (rate > 4097)
        return false;
    if (atomicExchange!(MemoryOrder.acq_rel)(&_claimed, cast(ubyte)1))
        return false;
    rate = rate < 2 ? 2 : rate;
    _clock = (rate - 2) << master_rate_shift;
    _byte_ns = cast(uint)((8UL * 1_000_000_000 * rate + bus_hz - 1) / bus_hz);
    _polar = 1 << config.cs_line;
    return true;
}

void spi_hw_close(ref SpiBus)
{
    atomicStore!(MemoryOrder.release)(_claimed, cast(ubyte)0);
}

// A write longer than one shift goes out alone; the last shift of the write also starts the read. The first four bytes out go
// through OPCODE most significant first, the rest through DATA0..7 little-endian, and the bytes in come back through DATA0..7.
Result spi_hw_submit(ref SpiBus bus, ref SpiOperation operation, ref const SpiTransfer transfer)
{
    if (transfer.duplex)
        return InternalResult.unsupported;

    const(ubyte)[] tx = cast(const(ubyte)[])transfer.write_data;
    ubyte[] rx = cast(ubyte[])transfer.read_data;
    immutable master = mmio_read(spi_master);
    mmio_write(spi_master, (master & ~(master_full_duplex | master_rate_mask | master_lsb_first | master_cpol | master_cpha)) | master_rs_slave_sel | master_more_bufmode | _clock);
    mmio_write(spi_polar, _polar);

    bool ok;
    do
    {
        immutable size_t out_n = tx.length < shift_bytes ? tx.length : shift_bytes;
        immutable size_t in_n = tx.length > shift_bytes ? 0 : rx.length < rx_bytes ? rx.length : rx_bytes;
        if (out_n)
        {
            uint op = 0;
            foreach (b; tx[0 .. out_n < 4 ? out_n : 4])
                op = op << 8 | b;
            mmio_write(spi_opcode, op);
            for (size_t i = 4; i < out_n; i += 4)
            {
                uint v = 0;
                foreach (k; 0 .. 4)
                {
                    if (i + k < out_n)
                        v |= tx[i + k] << (8 * k);
                }
                mmio_write(spi_opcode + cast(uint)i, v);
            }
        }
        mmio_write(spi_morebuf, cast(uint)((out_n < 4 ? out_n : 4) * 8) << 24 | cast(uint)(in_n * 8) << 12 | cast(uint)(out_n > 4 ? (out_n - 4) * 8 : 0));
        tx = tx[out_n .. $];
        mmio_write(spi_trans, mmio_read(spi_trans) | trans_start);
        ok = wait_idle(out_n + in_n);
        if (!ok)
            break;
        uint v;
        foreach (i; 0 .. in_n)
        {
            if ((i & 3) == 0)
                v = mmio_read(spi_opcode + 4 + cast(uint)i);
            rx[i] = cast(ubyte)v;
            v >>= 8;
        }
        rx = rx[in_n .. $];
    }
    while (tx.length || rx.length);

    if (!ok)
    {
        mmio_write(sysctl_base + sysc_rstctrl, mmio_read(sysctl_base + sysc_rstctrl) | rst_spi);
        mmio_write(sysctl_base + sysc_rstctrl, mmio_read(sysctl_base + sysc_rstctrl) & ~rst_spi);
    }
    mmio_write(spi_polar, 0);
    mmio_write(spi_master, master);
    spi_complete(operation, ok ? SpiError.none : SpiError.bus, SpiCallbackContext.thread);
    return Result.success;
}

Result spi_hw_cancel(ref SpiBus, ref SpiOperation)
    => InternalResult.unsupported;

Result spi_hw_suspend(ref SpiBus)
    => InternalResult.unsupported;

Result spi_hw_resume(ref SpiBus)
    => InternalResult.unsupported;


private:

enum uint spi_base = 0xBE00_0B00;

enum uint spi_trans  = spi_base + 0x00;
enum uint spi_opcode = spi_base + 0x04;
enum uint spi_master = spi_base + 0x28;
enum uint spi_morebuf = spi_base + 0x2C;
enum uint spi_polar  = spi_base + 0x38;

enum uint trans_start = 1 << 8;
enum uint trans_busy = 1 << 16;
enum uint master_more_bufmode = 1 << 2;
enum uint master_lsb_first = 1 << 3;
enum uint master_cpol = 1 << 4;
enum uint master_cpha = 1 << 5;
enum uint master_full_duplex = 1 << 10;
enum uint master_rate_shift = 16;
enum uint master_rate_mask = 0xFFF << master_rate_shift;
enum uint master_rs_slave_sel = 7u << 29;

enum uint num_cs = 2;
enum size_t shift_bytes = 36;
enum size_t rx_bytes = 32;

enum uint rst_spi = 1 << 18;

shared ubyte _claimed;
__gshared uint _clock;
__gshared uint _polar;
__gshared uint _byte_ns;

// A shift still busy 1 ms past its wire time never finished, and the NOR window reads through the controller too: it gets a reset.
bool wait_idle(size_t bytes)
{
    immutable deadline = get_time() + (bytes * _byte_ns).nsecs + 1000.usecs;
    while (mmio_read(spi_trans) & trans_busy)
    {
        if (get_time() >= deadline)
            return false;
        if (is_in_fibre() && !aborting())
            yield();
    }
    return true;
}
