// The I2C v2 masters of the F7 and H7, I2C1..I2C4 as ports 0..3, driven from their event and error interrupts.
module urt.driver.stm32.i2c;

version (STM32F4) {} else version = I2cV2;

version (I2cV2):

import urt.driver.gpio : DriveMode, Pull;
import urt.driver.i2c : I2cAddressMode, I2cBus, I2cBusConfig, I2cCallbackContext, I2cError, I2cOperation, I2cTransfer, i2c_clear_bus, i2c_complete;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.stm32 : clock_enable, pclk1_hz, rcc_apb1enr, rcc_base, reg_clear, reg_read, reg_write;
import urt.driver.stm32.gpio : gpio_input_read, gpio_output_init, gpio_output_set, gpio_release, gpio_set_function, gpio_set_pull;
import urt.driver.timer : TimerCallback, TimerRequest, oneshot_set, timer_cancel;
import urt.result : Result, InternalResult;
import urt.time : getTime, usecs;

nothrow @nogc:

enum uint num_i2c = 4;
enum bool has_i2c_cancel = true;

uint i2c_count()
    => num_i2c;

bool i2c_hw_open(ref I2cBus bus, uint port, ref const I2cBusConfig config)
{
    immutable bool defaults = config.sda_gpio == ubyte.max;
    immutable ubyte scl = defaults ? default_scl[port] : config.scl_gpio;
    immutable ubyte sda = defaults ? default_sda[port] : config.sda_gpio;
    immutable uint t = timing(kernel_hz[port], config.frequency);
    if (!routes(port, scl, false) || !routes(port, sda, true) || !t)
        return false;

    ref j = _jobs[port];
    j.scl = scl;
    j.sda = sda;
    j.half_us = cast(ubyte)(500_000 / config.frequency + 1);
    j.flags = config.internal_pullups ? Flag.pullups : 0;

    immutable base = i2c_base[port];
    clock_enable(clock_reg[port], clock_bit[port]);
    reg_write(base + cr1, 0);
    reg_write(base + timingr, t);
    if (!clear_bus(j))
    {
        power_down(port);
        return false;
    }
    reg_write(base + cr1, cr1_enable);
    foreach (irq; irqs[port])
        irq_handler_set(irq, &i2c_isr);
    irq_lines(port, true);
    return true;
}

void i2c_hw_close(ref I2cBus bus)
{
    immutable port = bus.port;
    irq_lines(port, false);
    foreach (irq; irqs[port])
        irq_handler_set(irq, null);
    power_down(port);
}

Result i2c_hw_submit(ref I2cBus bus, ref I2cOperation operation, ref const I2cTransfer transfer)
{
    immutable port = bus.port;
    immutable base = i2c_base[port];
    ref j = _jobs[port];
    j.write = cast(const(ubyte)[])transfer.write_data;
    j.read = cast(ubyte[])transfer.read_data;
    j.header = transfer.address_mode == I2cAddressMode.ten_bit ? transfer.address | cr2_add10 : (transfer.address & 0x7F) << 1;
    j.error = I2cError.none;
    j.flags = (j.flags & Flag.pullups) | (j.write.length ? 0 : Flag.reading);

    auto guard = irq_critical();
    if (!oneshot_set(_timeouts[port], (getTime() + transfer.timeout).ticks, expirers[port]))
        return InternalResult.failed;
    j.operation = &operation;
    immutable bool reading = (j.flags & Flag.reading) != 0;
    reg_write(base + cr2, j.header | (reading ? cr2_rd_wrn : 0) | chunk(reading ? j.read.length : j.write.length, reading) | cr2_start);
    return Result.success;
}

Result i2c_hw_cancel(ref I2cBus bus, ref I2cOperation operation)
{
    immutable port = bus.port;
    bool write_acked;
    {
        auto guard = irq_critical();
        if (_jobs[port].operation !is &operation)
            return InternalResult.invalid_parameter;
        write_acked = halt(port);
    }
    immutable bool recovered = recover(port);
    i2c_complete(operation, recovered ? I2cError.none : I2cError.bus, I2cCallbackContext.thread, write_acked, true);
    return Result.success;
}

private:

enum ubyte pa = 0, pb = 16, pc = 32, pd = 48, pf = 80, ph = 112;
enum ubyte af_i2c = 4;

immutable ubyte[num_i2c] default_scl = [pb + 6, pb + 10, pa + 8, pd + 12];
immutable ubyte[num_i2c] default_sda = [pb + 7, pb + 11, pc + 9, pd + 13];
immutable ubyte[2][num_i2c] irqs = [[31, 32], [33, 34], [72, 73], [95, 96]];

version (STM32H7)
{
    import urt.driver.stm32 : pclk4_hz, rcc_apb4enr;

    immutable uint[num_i2c] i2c_base = [0x4000_5400, 0x4000_5800, 0x4000_5C00, 0x5800_1C00];
    immutable uint[num_i2c] kernel_hz = [pclk1_hz, pclk1_hz, pclk1_hz, pclk4_hz];
    immutable uint[num_i2c] clock_reg = [rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb4enr];
    immutable ubyte[num_i2c] clock_bit = [21, 22, 23, 7];
}
else
{
    immutable uint[num_i2c] i2c_base = [0x4000_5400, 0x4000_5800, 0x4000_5C00, 0x4000_6000];
    immutable uint[num_i2c] kernel_hz = [pclk1_hz, pclk1_hz, pclk1_hz, pclk1_hz];
    immutable uint[num_i2c] clock_reg = [rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr];
    immutable ubyte[num_i2c] clock_bit = [21, 22, 23, 24];
}

struct Route
{
    ubyte pin, port;
    bool sda;
}

// The AF4 routes the F746 and H743 share.
immutable Route[20] i2c_routes = [
    Route(pb + 6, 0, false), Route(pb + 8, 0, false), Route(pb + 7, 0, true), Route(pb + 9, 0, true),
    Route(pb + 10, 1, false), Route(pf + 1, 1, false), Route(ph + 4, 1, false),
    Route(pb + 11, 1, true), Route(pf, 1, true), Route(ph + 5, 1, true),
    Route(pa + 8, 2, false), Route(ph + 7, 2, false), Route(pc + 9, 2, true), Route(ph + 8, 2, true),
    Route(pd + 12, 3, false), Route(pf + 14, 3, false), Route(ph + 11, 3, false),
    Route(pd + 13, 3, true), Route(pf + 15, 3, true), Route(ph + 12, 3, true),
];

bool routes(uint port, uint pin, bool sda) pure
{
    foreach (ref r; i2c_routes)
    {
        if (r.port == port && r.pin == pin && r.sda == sda)
            return true;
    }
    return false;
}

enum uint cr1     = 0x00;
enum uint cr2     = 0x04;
enum uint timingr = 0x10;
enum uint isr     = 0x18;
enum uint icr     = 0x1C;
enum uint rxdr    = 0x24;
enum uint txdr    = 0x28;

enum uint cr1_pe     = 1 << 0;
enum uint cr1_enable = cr1_pe | 1 << 1 | 1 << 2 | 1 << 4 | 1 << 5 | 1 << 6 | 1 << 7;

enum uint cr2_rd_wrn   = 1 << 10;
enum uint cr2_add10    = 1 << 11;
enum uint cr2_head10r  = 1 << 12;
enum uint cr2_start    = 1 << 13;
enum uint cr2_stop     = 1 << 14;
enum uint cr2_nbytes   = 0xFF << 16;
enum uint cr2_reload   = 1 << 24;

enum uint isr_txis  = 1 << 1;
enum uint isr_rxne  = 1 << 2;
enum uint isr_nackf = 1 << 4;
enum uint isr_stopf = 1 << 5;
enum uint isr_tc    = 1 << 6;
enum uint isr_tcr   = 1 << 7;
enum uint isr_berr  = 1 << 8;
enum uint isr_arlo  = 1 << 9;
enum uint isr_events = isr_nackf | isr_stopf | isr_berr | isr_arlo;

enum Flag : ubyte
{
    reading     = 1 << 0,
    write_acked = 1 << 1,
    pullups     = 1 << 2,
}

struct Job
{
    I2cOperation* operation;
    const(ubyte)[] write;
    ubyte[] read;
    ushort header;
    ubyte scl, sda;
    ubyte half_us;
    ubyte flags;
    I2cError error;
}

__gshared Job[num_i2c] _jobs;
__gshared TimerRequest[num_i2c] _timeouts;
immutable TimerCallback[num_i2c] expirers = [&expire!0, &expire!1, &expire!2, &expire!3];

version (STM32H7)
    enum long filter_max_ps = 260_000;
else
    enum long filter_max_ps = 150_000;
enum long filter_min_ps = 50_000;

// The SCLDEL and SDADEL bounds of RM0385/RM0433 for the analog filter on and the digital filter off, at the I2C-bus limits of each mode.
uint timing(uint kernel, uint frequency) pure
{
    if (frequency == 0 || frequency > 1_000_000)
        return 0;
    immutable bool standard = frequency <= 100_000, fast = frequency <= 400_000;
    immutable long rise_ps = standard ? 1_000_000 : fast ? 300_000 : 120_000;
    immutable long fall_ps = fast ? 300_000 : 120_000;
    immutable long setup_ps = standard ? 250_000 : fast ? 100_000 : 50_000;
    immutable long hold_max_ps = standard ? 3_450_000 : fast ? 900_000 : 450_000;
    immutable uint low_percent = standard ? 50 : 62;
    immutable long clock_ps = 1_000_000_000_000L / kernel;
    immutable long sdadel_min_ps = fall_ps - filter_min_ps - 3 * clock_ps;
    immutable long sdadel_max_ps = hold_max_ps - rise_ps - filter_max_ps - 4 * clock_ps;
    foreach (uint presc; 0 .. 16)
    {
        immutable long tick_ps = (presc + 1) * 1_000_000_000_000L / kernel;
        immutable long scldel = (rise_ps + setup_ps + tick_ps - 1) / tick_ps - 1;
        immutable long sdadel = sdadel_min_ps > 0 ? (sdadel_min_ps + tick_ps - 1) / tick_ps : 0;
        immutable uint period = kernel / (presc + 1) / frequency;
        immutable uint low = period * low_percent / 100;
        if (scldel > 15 || sdadel > 15 || sdadel * tick_ps > sdadel_max_ps || low < 2 || low > 256 || period - low < 2 || period - low > 256)
            continue;
        return cast(uint)(ulong(presc) << 28 | scldel << 20 | sdadel << 16 | (period - low - 1) << 8 | (low - 1));
    }
    return 0;
}

// ES0290/ES0392: a received reload chunk of more than one byte can lose its last byte.
uint chunk(size_t length, bool reading)
    => length > 255 ? (reading ? 1 : 255) << 16 | cr2_reload : (length & 0xFF) << 16;

void i2c_isr(uint irq)
{
    foreach (uint port; 0 .. num_i2c)
    {
        if (irq != irqs[port][0] && irq != irqs[port][1])
            continue;
        I2cOperation* operation;
        I2cError error;
        bool write_acked;
        {
            auto guard = irq_critical();
            operation = service(port, error);
            write_acked = (_jobs[port].flags & Flag.write_acked) != 0;
        }
        if (operation)
            i2c_complete(*operation, error, I2cCallbackContext.interrupt, write_acked);
        return;
    }
}

I2cOperation* service(uint port, out I2cError error)
{
    immutable base = i2c_base[port];
    ref j = _jobs[port];
    immutable uint status = reg_read(base + isr);
    if (!j.operation)
    {
        reg_write(base + icr, status & isr_events);
        return null;
    }
    if (status & isr_berr)
        reg_write(base + icr, isr_berr); // ES0290/ES0392: a master-mode bus error is spurious and the transfer continues
    if (status & isr_arlo)
    {
        reset(base);
        error = I2cError.arbitration_lost;
        return detach(port);
    }
    if (status & isr_nackf)
    {
        reg_write(base + icr, isr_nackf);
        j.error = I2cError.nack;
    }
    if (status & isr_stopf)
    {
        if (j.error == I2cError.nack)
            reset(base);
        else
            reg_write(base + icr, isr_stopf);
        error = j.error;
        return detach(port);
    }
    if (status & isr_rxne)
    {
        j.read[0] = reg_read(base + rxdr) & 0xFF;
        j.read = j.read[1 .. $];
    }
    if (status & isr_txis)
    {
        reg_write(base + txdr, j.write[0]);
        j.write = j.write[1 .. $];
    }
    immutable bool reading = (j.flags & Flag.reading) != 0;
    if (status & isr_tcr)
        reg_write(base + cr2, (reg_read(base + cr2) & ~(cr2_nbytes | cr2_reload)) | chunk(reading ? j.read.length : j.write.length, reading));
    else if (status & isr_tc)
    {
        if (!reading)
            j.flags |= Flag.write_acked;
        if (!reading && j.read.length)
        {
            j.flags |= Flag.reading;
            reg_write(base + cr2, j.header | (j.header & cr2_add10 ? cr2_head10r : 0) | cr2_rd_wrn | chunk(j.read.length, true) | cr2_start);
        }
        else
            reg_write(base + cr2, reg_read(base + cr2) | cr2_stop);
    }
    return null;
}

I2cOperation* detach(uint port)
{
    ref j = _jobs[port];
    I2cOperation* operation = j.operation;
    j.operation = null;
    timer_cancel(_timeouts[port]);
    return operation;
}

void expire(uint port)()
{
    I2cOperation* operation;
    bool write_acked;
    {
        auto guard = irq_critical();
        operation = _jobs[port].operation;
        if (!operation)
            return;
        write_acked = halt(port);
    }
    recover(port);
    i2c_complete(*operation, I2cError.timeout, I2cCallbackContext.interrupt, write_acked);
}

// Masks only this controller, so the recovery that follows runs with other interrupts live.
bool halt(uint port)
{
    irq_lines(port, false);
    detach(port);
    return (_jobs[port].flags & Flag.write_acked) != 0;
}

bool recover(uint port)
{
    immutable base = i2c_base[port];
    reg_write(base + cr1, 0);
    immutable bool clear = clear_bus(_jobs[port]);
    reg_write(base + cr1, cr1_enable);
    irq_lines(port, true);
    return clear;
}

void irq_lines(uint port, bool enable)
{
    foreach (irq; irqs[port])
    {
        if (enable)
            irq_line_enable(irq);
        else
            irq_line_disable(irq);
    }
}

// PE low for three APB cycles empties the TXDR byte a NACK strands, and frees the START an ES0290/ES0392 10-bit header NACK wedges.
void reset(uint base)
{
    reg_write(base + cr1, 0);
    reg_read(base + cr1);
    reg_write(base + cr1, cr1_enable);
}

void power_down(uint port)
{
    reg_write(i2c_base[port] + cr1, 0);
    reg_clear(rcc_base + clock_reg[port], 1u << clock_bit[port]);
    gpio_release(_jobs[port].scl);
    gpio_release(_jobs[port].sda);
}

Pull pull(ref const Job j)
    => j.flags & Flag.pullups ? Pull.up : Pull.none;

void attach_pins(ref const Job j)
{
    gpio_set_function(j.scl, af_i2c, pull(j), DriveMode.open_drain);
    gpio_set_function(j.sda, af_i2c, pull(j), DriveMode.open_drain);
}

bool clear_bus(ref const Job j)
{
    gpio_output_init(j.sda, true, DriveMode.open_drain);
    gpio_output_init(j.scl, true, DriveMode.open_drain);
    gpio_set_pull(j.sda, pull(j));
    gpio_set_pull(j.scl, pull(j));
    immutable bool clear = i2c_clear_bus!(pull_low, gpio_input_read)(j.sda, j.scl, j.half_us.usecs);
    attach_pins(j);
    return clear;
}

void pull_low(uint pin, bool low)
{
    gpio_output_set(pin, !low);
}

unittest
{
    assert(timing(100_000_000, 100_000) == (7 << 28 | 15 << 20 | 3 << 16 | 62 << 8 | 61));
    assert(timing(100_000_000, 400_000) == (2 << 28 | 13 << 20 | 8 << 16 | 31 << 8 | 50));
    assert(timing(42_000_000, 100_000) == (3 << 28 | 13 << 20 | 2 << 16 | 52 << 8 | 51));
    assert(timing(42_000_000, 400_000) == (1 << 28 | 8 << 20 | 4 << 16 | 19 << 8 | 31));
    version (STM32H7)
        assert(!timing(100_000_000, 1_000_000));
    else
        assert(timing(100_000_000, 1_000_000) == (1 << 28 | 8 << 20 | 2 << 16 | 18 << 8 | 30));
    assert(!timing(100_000_000, 2_000_000));
    foreach (uint port; 0 .. num_i2c)
        assert(routes(port, default_scl[port], false) && routes(port, default_sda[port], true));
}
