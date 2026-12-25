// Two PWM units of three timers. A timer drives one level onto a pair of outputs, so each timer is one PWM block that
// reaches any line of its pair.
module urt.driver.bk7258.pwm;

import urt.driver.bk7258;
import urt.driver.bk7258.timer : cycles;
import urt.driver.gpio : GpioLine, gpio_release, gpio_set_function;
import urt.driver.irq : irq_critical;
import urt.driver.pwm : PwmConfig;
import urt.result : InternalResult, Result;

nothrow @nogc:

enum uint num_hw_pwm = 6;

bool pwm_hw_reaches(uint port, GpioLine line)
    => line.chip == 0 && output_of(port, line.line) < 2;

Result pwm_hw_open(uint port, ref const PwmConfig config)
{
    if (!pwm_hw_reaches(port, config.output) || !config.frequency || !config.period || config.initial_duty > config.period)
        return InternalResult.invalid_parameter;
    immutable counts = (xtal_hz + config.frequency / 2) / config.frequency;
    if (counts < config.period || counts < min_counts)
        return InternalResult.invalid_parameter;

    immutable unit = port / 3, timer = port % 3;
    if (!_open[unit])
        unit_start(unit);
    _open[unit] |= 1 << timer;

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
    gpio_set_function(c.line, pwm_function);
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
        modify(unit, Reg.control, count_enable >> timer, 0);
        set_mode(unit, timer, high ? Mode.high : Mode.low);
        if (!is_static)
        {
            write(unit, Reg.event, update << timer);
            // It lands on the timer's slower clock, and would toggle the level if it came after the next step.
            immutable start = cycles();
            while (cycles() - start < cpu_hz / 1_000_000)
            {}
            set_mode(unit, timer, Mode.toggle);
            modify(unit, Reg.control, 0, count_enable >> timer);
        }
        c.running = !is_static;
    }
    return Result.success;
}

void pwm_hw_close(uint port)
{
    immutable unit = port / 3, timer = port % 3;
    gpio_release(_channels[port].line);
    modify(unit, Reg.control, count_enable >> timer, 0);
    modify(unit, Reg.output, 3 * output_enable << timer * 2, 0);
    _open[unit] &= ~(1 << timer);
    if (!_open[unit])
        clock_gate(unit, false);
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
    reset = 0x02,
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
enum uint count_enable = 1 << 2, reload_preload = 1 << 5, compare_preload = 1 << 8;
enum uint update = 1 << 9, output_enable = 1 << 12;
enum uint pwm_function = 1;
enum uint min_counts = 4;

static immutable ubyte[2][8] pins = [
    [18, 19], [22, 23], [24, 25], [32, 33], [34, 35], [36, 37], [6, 7], [8, 9]
];

__gshared Channel[num_hw_pwm] _channels;
__gshared ubyte[2] _open;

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

// The vendor's driver avoids a compare of one.
uint high_counts(uint duty, uint period, uint counts) pure
{
    immutable n = cast(uint)((cast(ulong)duty * counts + period / 2) / period);
    return n == 1 ? 2 : n;
}

void unit_start(uint unit)
{
    enum uint crystal_clock = 1 << 18, power_down = 1 << 4;
    {
        auto guard = irq_critical();
        sys_write(SysReg.power, sys_read(SysReg.power) & ~power_down);
        sys_write(SysReg.clock_div1, sys_read(SysReg.clock_div1) | crystal_clock << unit);
    }
    clock_gate(unit, true);
    write(unit, Reg.reset, 0);
    foreach (_; 0 .. 8)
        read(unit, Reg.reset);
    write(unit, Reg.reset, 1);
}

void clock_gate(uint unit, bool on)
{
    immutable mask = unit ? 1u << 12 : 1u << 3;
    auto guard = irq_critical();
    immutable value = sys_read(SysReg.clock_enable);
    sys_write(SysReg.clock_enable, on ? value | mask : value & ~mask);
}

void set_mode(uint unit, uint timer, Mode mode)
{
    modify(unit, Reg.output, 7 << 21 + timer * 3, mode << 21 + timer * 3);
}

uint address(uint unit, uint reg) pure
    => 0x458a_0000 + unit * 0x5_0000 + reg * 4;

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

static assert(pwm_hw_reaches(0, GpioLine(0, 18)) && pwm_hw_reaches(0, GpioLine(0, 7)) && pwm_hw_reaches(5, GpioLine(0, 37)));
static assert(!pwm_hw_reaches(1, GpioLine(0, 18)) && !pwm_hw_reaches(2, GpioLine(0, 6)) && !pwm_hw_reaches(0, GpioLine(1, 18)));
static assert(high_counts(1, 2, 26_000) == 13_000 && high_counts(uint.max, uint.max, 26_000) == 26_000);
