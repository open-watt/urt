// Units of three timers, two on the BK7258 and four on the BK7239N. A timer drives one level onto a pair of outputs. On
// the BK7258 those have fixed lines, so each timer is one PWM block that reaches any line of its pair. The BK7239N
// routes any timer to any line.
module urt.driver.bk7258.pwm;

import urt.driver.bk7258;
import urt.driver.bk7258.timer : cycles;
import urt.driver.gpio : GpioLine, gpio_release, gpio_set_function;
import urt.driver.irq : irq_critical;
import urt.driver.pwm : PwmConfig;
import urt.result : InternalResult, Result;

nothrow @nogc:

version (BK7239N)
    enum uint num_hw_pwm = 12;
else
    enum uint num_hw_pwm = 6;

bool pwm_hw_reaches(uint port, GpioLine line)
    => port < num_hw_pwm && line.chip == 0 && output_of(port, line.line) < 2;

Result pwm_hw_open(uint port, ref const PwmConfig config)
{
    if (!pwm_hw_reaches(port, config.output) || !config.frequency || !config.period || config.initial_duty > config.period)
        return InternalResult.invalid_parameter;
    immutable counts = (xtal_hz + config.frequency / 2) / config.frequency;
    if (counts < config.period || counts < min_counts)
        return InternalResult.invalid_parameter;

    immutable unit = port / 3, timer = port % 3;
    immutable block = port / block_ports;
    if (!_open[block])
        block_start(block);
    _open[block] |= 1 << port % block_ports;

    Channel* c = &_channels[port];
    *c = Channel(config.output.line, config.period, counts, false, config.inverted);

    modify(unit, Reg.prescaler, 0xff << timer * 8, 0);
    write(unit, Reg.reload + timer, counts - 1);
    // Each of a timer's three compares toggles the level; two stay out of reach.
    write(unit, Reg.compare + timer * 3 + 1, uint.max);
    write(unit, Reg.compare + timer * 3 + 2, uint.max);
    modify(unit, Reg.control, 0, (reload_preload | compare_preload) >> timer);
    pwm_hw_set_duty(port, config.initial_duty);
    modify(unit, Reg.output, 0, output_enable << timer * 2 + output_of(port, c.line));
    version (BK7239N)
        reg_write(pwm_base + (output_source + port) * 4, port * 2);
    gpio_set_function(c.line, pwm_function(port));
    return Result.success;
}

Result pwm_hw_set_duty(uint port, uint duty)
{
    immutable unit = port / 3, timer = port % 3;
    Channel* c = &_channels[port];
    immutable high = high_counts(c.inverted ? c.period - duty : duty, c.period, c.counts);
    immutable is_static = high == 0 || high == c.counts;
    auto guard = irq_critical();
    if (!is_static)
        write(unit, Reg.compare + timer * 3, high);
    if (is_static || !c.running)
    {
        // The timer only toggles the level, so it starts from a forced high with its count at zero.
        count(port, false);
        set_mode(unit, timer, high ? Mode.high : Mode.low);
        if (!is_static)
        {
            // Each step lands on the timer's slower clock, and one that overtakes another leaves the level stuck.
            settle();
            write(unit, Reg.event, initial_high | update << timer);
            settle();
            set_mode(unit, timer, Mode.toggle);
            count(port, true);
        }
        c.running = !is_static;
    }
    return Result.success;
}

void pwm_hw_close(uint port)
{
    immutable unit = port / 3, timer = port % 3;
    gpio_release(_channels[port].line);
    count(port, false);
    modify(unit, Reg.output, 3 * output_enable << timer * 2, 0);
    immutable block = port / block_ports;
    _open[block] &= ~(1 << port % block_ports);
    if (!_open[block])
        clock_gate(block, false);
}


private:

struct Channel
{
    uint line;
    uint period;
    uint counts;
    bool running;
    bool inverted;
}

enum Reg : uint
{
    control = 0x04,
    event = 0x09,
    output = 0x0a,
    prescaler = 0x0e,
    reload = 0x0f,
    compare = 0x15,
}

enum Mode : uint
{
    high = 2,
    toggle = 3,
    low = 4,
}

// Timer 0's bits. The control register holds the timers in descending order, the others in ascending.
enum uint reload_preload = 1 << 5, compare_preload = 1 << 8;
enum uint update = 1 << 9, output_enable = 1 << 12;
enum uint min_counts = 4;

__gshared Channel[num_hw_pwm] _channels;
__gshared ushort[num_hw_pwm / block_ports] _open;

version (BK7239N)
{
    enum uint initial_high = 7 << 22;       // each count starts there, whatever level came before
    enum uint block_ports = 12, block_stride = 0;       // one clock and reset for all
    enum uint pwm_base = 0x458a_0000, unit_stride = 0x100, unit_offset = 0x3c, timer_enables = 4, output_source = 0x10;

    uint output_of(uint port, uint line) pure
        => port < num_hw_pwm && line < 24 ? 0 : 2;

    uint pwm_function(uint port) pure
        => 44 + port;

    void count(uint port, bool on)
    {
        auto guard = irq_critical();
        immutable value = reg_read(pwm_base + timer_enables * 4);
        reg_write(pwm_base + timer_enables * 4, on ? value | 1 << port : value & ~(1 << port));
    }
}
else
{
    enum uint initial_high = 0;
    enum uint block_ports = 3, block_stride = 0x5_0000;
    enum uint pwm_base = 0x458a_0000, unit_stride = block_stride, unit_offset = 0;
    // P8 and P9 have PWM mux entries but did not carry the waveform on the WB5E.
    static immutable ubyte[2][7] pins = [
        [18, 19], [22, 23], [24, 25], [32, 33], [34, 35], [36, 37], [6, 7]
    ];

    // The line's place in the port's pair, or 2 if the port does not reach it.
    uint output_of(uint port, uint line) pure
    {
        for (uint i = port; i < pins.length; i += num_hw_pwm)
        {
            if (line == pins[i][0] || line == pins[i][1])
                return line - pins[i][0];
        }
        return 2;
    }

    uint pwm_function(uint) pure
        => 1;

    void count(uint port, bool on)
    {
        immutable enable = 1 << 2 - port % 3;
        modify(port / 3, Reg.control, on ? 0 : enable, on ? enable : 0);
    }
}

// The vendor's driver avoids a compare of one.
uint high_counts(uint duty, uint period, uint counts) pure
{
    immutable n = cast(uint)((cast(ulong)duty * counts + period / 2) / period);
    return n == 1 ? 2 : n;
}

void block_start(uint block)
{
    enum uint crystal_clock = 1 << 18, power_down = 1 << 4;
    immutable reset = pwm_base + block * block_stride + 2 * 4;
    {
        auto guard = irq_critical();
        sys_write(SysReg.power, sys_read(SysReg.power) & ~power_down);
        version (BK7239N)
            sys_write(SysReg.clock_div1, sys_read(SysReg.clock_div1) & ~crystal_clock);
        else
            sys_write(SysReg.clock_div1, sys_read(SysReg.clock_div1) | crystal_clock << block);
    }
    clock_gate(block, true);
    reg_write(reset, 0);
    foreach (_; 0 .. 8)
        reg_read(reset);
    reg_write(reset, 1);
}

void clock_gate(uint block, bool on)
{
    immutable mask = block ? 1u << 12 : 1u << 3;
    auto guard = irq_critical();
    immutable value = sys_read(SysReg.clock_enable);
    sys_write(SysReg.clock_enable, on ? value | mask : value & ~mask);
}

void settle()
{
    immutable start = cycles();
    while (cycles() - start < cpu_hz / 500_000)
    {}
}

void set_mode(uint unit, uint timer, Mode mode)
{
    modify(unit, Reg.output, 7 << 21 + timer * 3, mode << 21 + timer * 3);
}

uint address(uint unit, uint reg) pure
    => pwm_base + unit * unit_stride + (unit_offset + reg) * 4;

uint read(uint unit, uint reg)
    => reg_read(address(unit, reg));

void write(uint unit, uint reg, uint value)
{
    reg_write(address(unit, reg), value);
}

void modify(uint unit, uint reg, uint clear, uint set)
{
    write(unit, reg, (read(unit, reg) & ~clear) | set);
}

version (BK7239N) {}
else
{
    static assert(pwm_hw_reaches(0, GpioLine(0, 18)) && pwm_hw_reaches(0, GpioLine(0, 7)) && pwm_hw_reaches(5, GpioLine(0, 37)));
    static assert(!pwm_hw_reaches(1, GpioLine(0, 8)) && !pwm_hw_reaches(1, GpioLine(0, 9)));
    static assert(!pwm_hw_reaches(1, GpioLine(0, 18)) && !pwm_hw_reaches(2, GpioLine(0, 6)) && !pwm_hw_reaches(0, GpioLine(1, 18)));
}
static assert(high_counts(1, 2, 26_000) == 13_000 && high_counts(uint.max, uint.max, 26_000) == 26_000);
