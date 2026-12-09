module urt.driver.bk7231.i2c;

import core.volatile : volatileLoad, volatileStore;

import urt.driver.bk7231.timer : slow_timer_hz, slow_timer_set_oneshot;
import urt.driver.bk7231.gpio : gpio_pad_level, gpio_pull_low;
import urt.driver.gpio : Pull, gpio_release, gpio_set_function;
import urt.driver.i2c : I2cAddressMode, I2cBus, I2cBusConfig, I2cCallbackContext, I2cError, I2cOperation, I2cOperationState, I2cTransfer, i2c_clear_bus, i2c_complete;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.result : Result, InternalResult;
import urt.time : Duration, usecs;

nothrow @nogc:

enum uint num_i2c = 2;
enum bool has_i2c_cancel = true;
enum I2cBusConfig test_i2c_config = I2cBusConfig(100_000, 21, 20);

uint i2c_count()
    => num_i2c;

void i2c_hw_init()
{
    reg_write(icu_peri_clk_mux, reg_read(icu_peri_clk_mux) | pclk_26m_i2c1 | pclk_26m_i2c2);
}

bool i2c_hw_open(ref I2cBus bus, uint port, ref const I2cBusConfig config)
{
    ref c = controllers[port];
    ref j = _jobs[port];
    immutable uint div = freq_div(config.frequency);
    if ((config.sda_gpio != ubyte.max && (config.sda_gpio != c.sda || config.scl_gpio != c.scl)) || div > freq_div_max)
        return false;
    j.div = cast(ushort)div;
    j.flags = config.internal_pullups ? Flag.pullups : 0u;
    reg_write(icu_peri_clk_pwd, reg_read(icu_peri_clk_pwd) & ~c.clk_pwd);
    reg_write(c.config, 0);
    if (!clear_bus(c, j))
    {
        power_down(c);
        return false;
    }
    reset(c, j);
    irq_handler_set(c.irq, &i2c_isr);
    irq_line_enable(c.irq);
    return true;
}

void i2c_hw_close(ref I2cBus bus)
{
    ref c = controllers[bus.port];
    irq_line_disable(c.irq);
    irq_handler_set(c.irq, null);
    power_down(c);
}

Result i2c_hw_submit(ref I2cBus bus, ref I2cOperation operation, ref const I2cTransfer transfer)
{
    ref c = controllers[bus.port];
    ref j = _jobs[bus.port];
    immutable ten = transfer.address_mode == I2cAddressMode.ten_bit;
    j.write = cast(const(ubyte)[])transfer.write_data;
    j.read = cast(ubyte[])transfer.read_data;
    j.address = transfer.address;
    j.header = cast(ubyte)(ten ? 0xF0 | ((transfer.address >> 7) & 6) : transfer.address << 1);
    j.flags = cast(ubyte)((j.flags & Flag.pullups) | (ten ? Flag.low_pending : j.write.length ? 0 : Flag.reading));
    auto guard = irq_critical();
    j.operation = &operation;
    reg_write(c.dat, j.header | !!(j.flags & Flag.reading));
    reg_write(c.ctl, (reg_read(c.ctl) & ~c.si) | c.go);
    slow_timer_set_oneshot(bus.port, timeout_ticks(transfer.timeout), &deadline);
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
    immutable bool clear = recover(port, Recovery.clear_bus);
    irq_line_enable(controllers[port].irq);
    i2c_complete(operation, clear ? I2cError.none : I2cError.bus, I2cCallbackContext.thread, write_acked, true);
    return Result.success;
}


private:

struct Controller
{
    uint config, ctl;
    uint sta, sto, ack_rx, ack_tx, si, tx_mode, go, arb_lost, scl_timeout;
    uint config_bits;
    ubyte clk_pwd, sda, scl, function_id, irq;

    uint dat() const nothrow @nogc => ctl + 4;
}

immutable Controller[num_i2c] controllers = [
    Controller(0x0080_2300, 0x0080_2300,
        1 << 1, 1 << 2, 1 << 17, 1 << 3, 1 << 16, 1 << 4, 1 << 1 | 1 << 4 | 1 << 0, 0, 0,
        0, 1 << 2, 21, 20, 0, 2),
    Controller(0x0080_2600, 0x0080_2604,
        1 << 10, 1 << 9, 1 << 8, 1 << 8, 1 << 0, 0, 1 << 10, 1 << 3, 1 << 1,
        3 << 0 | 4 << 3 | 0xF << 16 | 3 << 26 | 1 << 28 | 1 << 29 | 1 << 30 | 1u << 31, 1 << 5, 1, 0, 1, 5),
];

enum Flag : ubyte
{
    low_pending = 1 << 0,
    reading     = 1 << 1,
    write_acked = 1 << 2,
    pullups     = 1 << 3,
}

enum Recovery : ubyte
{
    none,
    reset,
    clear_bus,
}

struct Job
{
    I2cOperation* operation;
    const(ubyte)[] write;
    ubyte[] read;
    ushort address;
    ushort div;
    ubyte header;
    ubyte flags;
}

__gshared Job[num_i2c] _jobs;

enum uint icu_peri_clk_mux = 0x0080_2000;
enum uint icu_peri_clk_pwd = 0x0080_2008;
enum uint pclk_26m_i2c1    = 1 << 2;
enum uint pclk_26m_i2c2    = 1 << 4;
enum uint pclk_hz          = 26_000_000;
enum uint freq_div_shift   = 6;
enum uint freq_div_max     = 0x3FF;

// i2c_pub.h I2C_CLK_DIVID: SCL = pclk / (3 * (div + 1) + 6)
uint freq_div(uint frequency)
{
    uint cycles = pclk_hz / frequency + (pclk_hz % frequency != 0);
    return cycles > 9 ? (cycles - 6 + 2) / 3 - 1 : 0;
}

uint timeout_ticks(Duration timeout)
{
    enum uint per_ms = slow_timer_hz / 1000;
    immutable ulong ms = timeout.as!"msecs";
    return ms < uint.max / per_ms ? cast(uint)(ms + 1) * per_ms : uint.max;
}

void attach_pins(ref immutable Controller c, ref const Job j)
{
    immutable pull = j.flags & Flag.pullups ? Pull.up : Pull.none;
    gpio_set_function(c.sda, c.function_id, pull);
    gpio_set_function(c.scl, c.function_id, pull);
}

void reset(ref immutable Controller c, ref const Job j)
{
    reg_write(c.config, 0);
    if (c.ctl != c.config)
        reg_write(c.ctl, 0);
    reg_write(c.config, c.config_bits | j.div << freq_div_shift);
}

bool clear_bus(ref immutable Controller c, ref const Job j)
{
    immutable bool clear = i2c_clear_bus!(gpio_pull_low, gpio_pad_level)(c.sda, c.scl, ((3 * (j.div + 1) + 6) / 52 + 1).usecs);
    attach_pins(c, j);
    return clear;
}

void power_down(ref immutable Controller c)
{
    reg_write(c.config, 0);
    reg_write(icu_peri_clk_pwd, reg_read(icu_peri_clk_pwd) | c.clk_pwd);
    gpio_release(c.sda);
    gpio_release(c.scl);
}

bool detach(uint port)
{
    ref j = _jobs[port];
    j.operation = null;
    slow_timer_set_oneshot(port, 0, null);
    return (j.flags & Flag.write_acked) != 0;
}

// Masks only this controller, so the recovery that follows runs with other interrupts live.
bool halt(uint port)
{
    irq_line_disable(controllers[port].irq);
    return detach(port);
}

bool recover(uint port, Recovery recovery)
{
    ref c = controllers[port];
    ref j = _jobs[port];
    bool clear = true;
    if (recovery == Recovery.clear_bus)
    {
        reg_write(c.config, 0);
        clear = clear_bus(c, j);
    }
    if (recovery != Recovery.none)
        reset(c, j);
    return clear;
}

void deadline(uint port)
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
    recover(port, Recovery.clear_bus);
    irq_line_enable(controllers[port].irq);
    i2c_complete(*operation, I2cError.timeout, I2cCallbackContext.interrupt, write_acked);
}

void resume(ref immutable Controller c, uint v)
{
    reg_write(c.ctl, v & ~c.si);
}

bool stop(ref immutable Controller c, uint v)
{
    resume(c, v | c.sto);
    return true;
}

void i2c_isr(uint irq)
{
    immutable uint port = irq == controllers[1].irq;
    ref c = controllers[port];
    ref j = _jobs[port];
    I2cOperation* operation;
    I2cError error;
    bool write_acked;
    {
        auto guard = irq_critical();
        immutable uint v = reg_read(c.ctl);
        operation = j.operation;
        if (!operation)
        {
            resume(c, v);
            return;
        }
        if (!advance(c, j, v, error))
            return;
        write_acked = detach(port);
    }
    recover(port, error == I2cError.timeout ? Recovery.clear_bus : error == I2cError.arbitration_lost ? Recovery.reset : Recovery.none);
    i2c_complete(*operation, error, I2cCallbackContext.interrupt, write_acked);
}

bool advance(ref immutable Controller c, ref Job j, uint v, ref I2cError error)
{
    if (v & c.arb_lost)
    {
        error = I2cError.arbitration_lost;
        return true;
    }
    if (v & c.scl_timeout)
    {
        error = I2cError.timeout;
        return true;
    }
    if (!(v & c.si))
        return false;

    if (v & c.sta)
    {
        v &= ~c.sta;
        if (!(v & c.ack_rx))
        {
            error = I2cError.nack;
            return stop(c, v);
        }
        if (j.flags & Flag.reading)
        {
            j.flags |= Flag.write_acked;
            resume(c, v & ~c.tx_mode);
            return false;
        }
    }
    else if (j.flags & Flag.reading)
    {
        j.read[0] = cast(ubyte)reg_read(c.dat);
        j.read = j.read[1 .. $];
        if (!j.read.length)
            return stop(c, v & ~c.ack_tx);
        resume(c, v | c.ack_tx);
        return false;
    }
    else if (!(v & c.ack_rx))
    {
        error = I2cError.nack;
        return stop(c, v);
    }

    if (j.flags & Flag.low_pending)
    {
        j.flags &= ~Flag.low_pending;
        reg_write(c.dat, j.address & 0xFF);
    }
    else if (j.write.length)
    {
        reg_write(c.dat, j.write[0]);
        j.write = j.write[1 .. $];
    }
    else if (j.read.length)
    {
        j.flags |= Flag.reading | Flag.write_acked;
        reg_write(c.dat, j.header | 1);
        v |= c.go;
    }
    else
        return stop(c, v);
    resume(c, v);
    return false;
}

uint reg_read(uint addr)
    => volatileLoad(cast(uint*)(cast(size_t)addr));

void reg_write(uint addr, uint val)
{
    volatileStore(cast(uint*)(cast(size_t)addr), val);
}
