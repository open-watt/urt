// The SoC's single I2C master ("SM0"), on its fixed pins GPIO3 (SDA) and GPIO4 (SCL).
module urt.driver.mt7621.i2c;

import urt.driver.i2c : I2cAddressMode, I2cBus, I2cBusConfig, I2cCallbackContext, I2cError, I2cOperation, I2cTransfer, i2c_complete;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.mt7621 : mmio_read, mmio_write, sysctl_base, sysc_rstctrl;
import urt.result : Result, InternalResult;
import urt.time;

nothrow @nogc:

enum uint num_i2c = 1;
enum bool has_i2c_cancel = true;
enum I2cBusConfig test_i2c_config = I2cBusConfig(100_000, 3, 4);

uint i2c_count()
    => num_i2c;

bool i2c_hw_open(ref I2cBus bus, uint port, ref const I2cBusConfig config)
{
    if (port != 0 || config.sda_gpio != 3 || config.scl_gpio != 4)
        return false;

    auto guard = irq_critical();
    immutable uint cycles = periph_hz / config.frequency;
    _clk_div = cycles <= 100 ? 99 : cycles > 2048 ? 2047 : cycles - 1;
    reset();
    mux_gpio(false);
    stop_timer();
    irq_handler_set(timer_irq, &handle_irq);
    irq_line_enable(timer_irq);
    return true;
}

void i2c_hw_close(ref I2cBus bus)
{
    auto guard = irq_critical();
    irq_line_disable(timer_irq);
    irq_handler_set(timer_irq, null);
    mmio_write(i2c_base + sm0ctl0, 0);
}

Result i2c_hw_submit(ref I2cBus bus, ref I2cOperation operation, ref const I2cTransfer transfer)
{
    auto guard = irq_critical();
    if (mmio_read(i2c_base + sm0ctl1) & ctl1_tri)
        return InternalResult.failed;

    _operation = &operation;
    _write = cast(const(ubyte)[])transfer.write_data;
    _read = cast(ubyte[])transfer.read_data;
    _address = transfer.address;
    _ten_bit = transfer.address_mode == I2cAddressMode.ten_bit;
    _reading = !_ten_bit && !_write.length;
    _write_acked = false;
    _error = I2cError.none;
    _deadline = getTime() + transfer.timeout;
    command(Phase.start, ctl1_start);
    return Result.success;
}

Result i2c_hw_cancel(ref I2cBus bus, ref I2cOperation operation)
{
    bool write_acked;
    bool recovered;
    {
        auto guard = irq_critical();
        if (_operation !is &operation)
            return InternalResult.invalid_parameter;
        recovered = abort_transfer(write_acked);
    }
    i2c_complete(operation, recovered ? I2cError.none : I2cError.bus, I2cCallbackContext.thread, write_acked, true);
    return Result.success;
}


private:

enum uint i2c_base = 0xBE00_0900;
enum uint periph_hz = 50_000_000;
enum uint timer_irq = 30;

enum uint sm0cfg2 = 0x28;
enum uint sm0ctl0 = 0x40;
enum uint sm0ctl1 = 0x44;
enum uint sm0d0   = 0x50;
enum uint sm0d1   = 0x54;

enum uint ctl0_scl_stretch   = 1 << 0;
enum uint ctl0_en            = 1 << 1;
enum uint ctl1_tri           = 1 << 0;
enum uint ctl1_start         = 1 << 4;
enum uint ctl1_write         = 2 << 4;
enum uint ctl1_stop          = 3 << 4;
enum uint ctl1_read_last     = 4 << 4;
enum uint ctl1_read          = 5 << 4;

enum uint timer_status = 0xBE00_0100;
enum uint timer_ctl    = 0xBE00_0110;
enum uint timer_load   = 0xBE00_0114;
enum uint timer_enable = 1 << 7;
enum uint timer_reload = 1 << 4;

enum uint gpio_dir  = 0xBE00_0600;
enum uint gpio_data = 0xBE00_0620;
enum uint gpio_clr  = 0xBE00_0640;
enum uint sda = 1 << 3;
enum uint scl = 1 << 4;
enum uint sysc_gpio_mode        = 0x60;
enum uint gpio_mode_i2c_as_gpio = 1 << 2;
enum uint rst_i2c               = 1 << 16;

enum Phase : ubyte
{
    start,
    address,
    write,
    read,
    stop,
}

__gshared I2cOperation* _operation;
__gshared const(ubyte)[] _write;
__gshared ubyte[] _read;
__gshared MonoTime _deadline;
__gshared uint _clk_div;
__gshared ushort _address;
__gshared Phase _phase;
__gshared ubyte _count;
__gshared I2cError _error;
__gshared bool _ten_bit, _reading, _write_acked;

void handle_irq(uint)
{
    if (!(mmio_read(timer_status) & 1))
        return;
    stop_timer();

    I2cOperation* operation = _operation;
    if (!operation)
        return;
    if (getTime() >= _deadline)
    {
        bool write_acked;
        abort_transfer(write_acked);
        i2c_complete(*operation, I2cError.timeout, I2cCallbackContext.interrupt, write_acked);
        return;
    }
    immutable status = mmio_read(i2c_base + sm0ctl1);
    if (status & ctl1_tri)
    {
        arm_timer(10);
        return;
    }
    if (advance(status))
        return;
    _operation = null;
    i2c_complete(*operation, _error, I2cCallbackContext.interrupt, _write_acked);
}

bool advance(uint status)
{
    if ((_phase == Phase.address || _phase == Phase.write) && !acked(status))
    {
        _error = I2cError.nack;
        command(Phase.stop, ctl1_stop);
        return true;
    }

    final switch (_phase)
    {
        case Phase.start:
            immutable uint header = _ten_bit ? 0xF0 | ((_address >> 7) & 6) : _address << 1;
            immutable bool low_byte = _ten_bit && !_reading;
            mmio_write(i2c_base + sm0d0, low_byte ? header | (_address & 0xFF) << 8 : header | _reading);
            command(Phase.address, ctl1_write, low_byte ? 2 : 1);
            return true;
        case Phase.write:
            _write = _write[_count .. $];
            _write_acked = _write.length == 0;
            goto case Phase.address;
        case Phase.address:
            if (_reading)
                read_page();
            else if (_write.length)
                write_page();
            else if (_read.length)
            {
                _reading = true;
                command(Phase.start, ctl1_start);
            }
            else
                command(Phase.stop, ctl1_stop);
            return true;
        case Phase.read:
            uint[2] words = [mmio_read(i2c_base + sm0d0), mmio_read(i2c_base + sm0d1)];
            foreach (i; 0 .. _count)
                _read[i] = cast(ubyte)(words[i >> 2] >> ((i & 3) * 8));
            _read = _read[_count .. $];
            if (_read.length)
                read_page();
            else
                command(Phase.stop, ctl1_stop);
            return true;
        case Phase.stop:
            return false;
    }
}

void command(Phase phase, uint mode, ubyte count = 1)
{
    _phase = phase;
    _count = count;
    mmio_write(i2c_base + sm0ctl1, mode | ctl1_tri | (cast(uint)(count - 1) << 8));
    // SM0 raises no completion IRQ on the RB760iGS. Check TRI after the wire time plus two SCL periods.
    immutable uint bits = phase == Phase.start || phase == Phase.stop ? 2 : 9u * count + 2;
    arm_timer(bits * (_clk_div + 1) / (periph_hz / 1_000_000) + 1);
}

bool acked(uint status)
{
    immutable uint mask = ((1u << _count) - 1) << 16;
    return (status & mask) == mask;
}

void write_page()
{
    immutable ubyte count = _write.length < 8 ? cast(ubyte)_write.length : 8;
    uint[2] words;
    foreach (i; 0 .. count)
        words[i >> 2] |= _write[i] << ((i & 3) * 8);
    mmio_write(i2c_base + sm0d0, words[0]);
    mmio_write(i2c_base + sm0d1, words[1]);
    command(Phase.write, ctl1_write, count);
}

void read_page()
{
    immutable bool more = _read.length > 8;
    command(Phase.read, more ? ctl1_read : ctl1_read_last, more ? 8 : cast(ubyte)_read.length);
}

void reset()
{
    mmio_write(sysctl_base + sysc_rstctrl, mmio_read(sysctl_base + sysc_rstctrl) | rst_i2c);
    mmio_write(sysctl_base + sysc_rstctrl, mmio_read(sysctl_base + sysc_rstctrl) & ~rst_i2c);
    mmio_write(i2c_base + sm0ctl0, (_clk_div << 16) | ctl0_en | ctl0_scl_stretch);
    mmio_write(i2c_base + sm0cfg2, 0);
}

void arm_timer(uint delay_us)
{
    immutable long remaining_us = (_deadline - getTime()).as!"usecs"();
    immutable uint count = remaining_us <= 0 ? 1 : remaining_us < delay_us ? cast(uint)remaining_us + 1 : delay_us;
    mmio_write(timer_load, count);
    mmio_write(timer_ctl, (1 << 16) | timer_enable | timer_reload);
}

void stop_timer()
{
    mmio_write(timer_ctl, 0);
    mmio_write(timer_status, 1);
}

bool abort_transfer(out bool write_acked)
{
    immutable status = mmio_read(i2c_base + sm0ctl1);
    write_acked = _write_acked ||
        (_phase == Phase.write && _write.length == _count && !(status & ctl1_tri) && acked(status));
    _operation = null;
    stop_timer();
    reset();
    return clear_bus();
}

void mux_gpio(bool gpio)
{
    immutable uint addr = sysctl_base + sysc_gpio_mode;
    immutable uint mode = mmio_read(addr) & ~gpio_mode_i2c_as_gpio;
    mmio_write(addr, mode | (gpio ? gpio_mode_i2c_as_gpio : 0));
}

bool clear_bus()
{
    immutable uint released = mmio_read(gpio_dir) & ~(sda | scl);
    mmio_write(gpio_dir, released);
    mmio_write(gpio_clr, sda | scl);
    mux_gpio(true);
    scope (exit)
    {
        mmio_write(gpio_dir, released);
        mux_gpio(false);
    }

    immutable half = ((cast(long)_clk_div + 100) / 100).usecs;
    // Share the stretch budget across the pulses and STOP to bound interrupt latency on timeout.
    immutable stretch_deadline = getTime() + 1.msecs;
    void hold()
    {
        immutable edge = getTime() + half;
        while (getTime() < edge)
        {}
    }

    bool release_scl(uint low)
    {
        mmio_write(gpio_dir, released | low);
        while (!(mmio_read(gpio_data) & scl))
        {
            if (getTime() >= stretch_deadline)
                return false;
        }
        hold();
        return true;
    }

    if (!release_scl(0))
        return false;
    for (uint i = 0; i < 9 && !(mmio_read(gpio_data) & sda); ++i)
    {
        mmio_write(gpio_dir, released | scl);
        hold();
        if (!release_scl(0))
            return false;
    }
    mmio_write(gpio_dir, released | scl);
    mmio_write(gpio_dir, released | scl | sda);
    hold();
    if (!release_scl(sda))
        return false;
    mmio_write(gpio_dir, released);
    hold();
    return (mmio_read(gpio_data) & (scl | sda)) == (scl | sda);
}
