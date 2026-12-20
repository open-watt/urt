module urt.driver.ameba.pwm;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.gpio : GpioLine, gpio_release, gpio_set_function;
import urt.driver.pwm : PwmConfig;
import urt.driver.ameba.timer : mtime_read;
import urt.result : InternalResult, Result;

nothrow @nogc:

enum uint num_hw_pwm = 18;

bool pwm_hw_reaches(uint port, GpioLine line)
    => line.chip == 0 && port < num_hw_pwm &&
        (line.line == pins[port] || (port == 17 && line.line == 32 + 7));

bool pwm_hw_shares(uint, uint) => true;

Result pwm_hw_open(uint port, ref const PwmConfig config)
{
    if (!pwm_hw_reaches(port, config.output) || !config.period || config.period > ushort.max ||
        !config.frequency || config.initial_duty > config.period)
        return InternalResult.invalid_parameter;

    if (_users)
    {
        if (_frequency != config.frequency || _period != config.period)
            return InternalResult.failed;
    }
    else
    {
        immutable clock = XTAL_ClkGet();
        immutable div = divider(clock, config.frequency);
        if (!div)
            return InternalResult.invalid_parameter;
        immutable counts = cycles(clock / div, config.frequency);
        if (counts < config.period)
            return InternalResult.invalid_parameter;
        if (!start(div, counts))
            return InternalResult.failed;
        _frequency = config.frequency;
        _period = config.period;
        _counts = counts;
    }

    ++_users;
    if (port == 17)
        _pb7 = config.output.line == 32 + 7;
    immutable flags = enable | preload | (config.inverted ? invert : 0);
    write(channel(port), flags | compare(config.initial_duty, _period, _counts));
    gpio_set_function(config.output.line, pwm_hs);
    return Result.success;
}

Result pwm_hw_set_duty(uint port, uint duty)
{
    immutable addr = channel(port);
    write(addr, (read(addr) & ~0xffffu) | compare(duty, _period, _counts));
    return Result.success;
}

void pwm_hw_close(uint port)
{
    gpio_release(port == 17 && _pb7 ? 32 + 7 : pins[port]);
    write(channel(port), 0);
    if (--_users == 0)
        write(tim5, stop);
}

private:

extern(C) uint XTAL_ClkGet();

static immutable ubyte[num_hw_pwm] pins = [
    12, 13, 23, 24, 25, 26, 28, 30,
    32 + 4, 32 + 5, 32 + 18, 32 + 19, 32 + 20, 32 + 21, 32 + 22, 32 + 23, 32 + 24, 32 + 25
];

enum uint tim5 = 0x4000_2280;
enum uint stop = 2;
enum uint running = 1 << 8;
enum uint update_done = 1u << 31;
enum uint enable = 1 << 24;
enum uint preload = 1 << 25;
enum uint invert = 1 << 26;
enum uint pwm_hs = 9;

__gshared uint _frequency, _period, _counts;
__gshared ubyte _users;
__gshared bool _pb7;

uint channel(uint port) => tim5 + 0x20 + port * 4;

uint read(uint addr) => volatileLoad(cast(uint*)addr);

void write(uint addr, uint value)
{
    volatileStore(cast(uint*)addr, value);
}

uint cycles(uint clock, uint frequency) pure => (clock + frequency / 2) / frequency;

uint divider(uint clock, uint frequency) pure
{
    if (!frequency || frequency > clock)
        return 0;
    immutable div = 1 + (cycles(clock, frequency) - 1) / ushort.max;
    return div <= 256 ? div : 0;
}

uint compare(uint duty, uint period, uint counts) pure => (duty * counts + period / 2) / period;

bool wait_flag(uint addr, uint mask, uint wanted)
{
    immutable start_tick = mtime_read();
    while ((read(addr) & mask) != wanted)
        if (mtime_read() - start_tick >= 32)
            return false;
    return true;
}

bool start(uint div, uint counts)
{
    enum timer_gate = 1u << 16;
    write(0x4000_0200, read(0x4000_0200) | timer_gate);
    write(0x4000_0210, read(0x4000_0210) | timer_gate);
    write(tim5, stop);
    if (!wait_flag(tim5, running, 0))
        return false;
    write(tim5 + 4, 0);
    write(tim5 + 8, 0);
    write(tim5 + 0x18, div - 1);
    write(tim5 + 0x1c, counts - 1);
    write(tim5 + 0x0c, update_done);
    write(tim5 + 0x10, 1);
    if (!wait_flag(tim5 + 0x0c, update_done, update_done))
        return false;
    write(tim5 + 0x0c, read(tim5 + 0x0c));
    write(tim5, 1);
    return wait_flag(tim5, running, running);
}

static assert(pwm_hw_reaches(0, GpioLine(0, 12)) && pwm_hw_reaches(1, GpioLine(0, 13)));
static assert(!pwm_hw_reaches(2, GpioLine(0, 14)));
static assert(divider(40_000_000, 4000) == 1 && cycles(40_000_000, 4000) == 10_000);
static assert(divider(40_000_000, 1) == 0);
static assert(compare(128, 256, 10_000) == 5000 && compare(256, 256, 10_000) == 10_000);
