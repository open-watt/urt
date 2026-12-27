module urt.driver.bk7231.pwm;

version (BK7238):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.gpio : GpioLine, gpio_set_function, gpio_release;
import urt.driver.irq : irq_critical;
import urt.driver.pwm : PwmConfig;
import urt.result : InternalResult, Result;

nothrow @nogc:

enum uint num_hw_pwm = 6;

bool pwm_hw_reaches(uint port, GpioLine line)
    => !line.chip && port < pins.length && line.line == pins[port];

Result pwm_hw_open(uint port, ref const PwmConfig cfg)
{
    if (!pwm_hw_reaches(port, cfg.output) || !cfg.frequency || cfg.frequency > clock / 2 ||
        !cfg.period || cfg.initial_duty > cfg.period)
        return InternalResult.invalid_parameter;

    auto guard = irq_critical();
    uint ticks = (clock + cfg.frequency / 2) / cfg.frequency;
    if (cfg.hardware_required && clock % cfg.frequency)
        return InternalResult.unsupported;
    channels[port] = Channel(ticks, cfg.period, cfg.inverted);
    enable_clock(port);
    configure(port, cfg.initial_duty);
    gpio_set_function(pins[port], mux[port]);
    return Result.success;
}

Result pwm_hw_set_duty(uint port, uint duty)
{
    auto guard = irq_critical();
    if (port >= num_hw_pwm || !channels[port].period || duty > channels[port].period)
        return InternalResult.invalid_parameter;
    configure(port, duty);
    return Result.success;
}

void pwm_hw_close(uint port)
{
    auto guard = irq_critical();
    gpio_release(pins[port]);
    stop(port);
}

private:

enum uint clock = 26_000_000;
enum uint icu = 0x0080_2000;
immutable ubyte[6] pins = [6, 7, 8, 9, 24, 26];
immutable ubyte[6] mux = [1, 0, 0, 0, 1, 0];

struct Channel
{
    uint ticks, period;
    bool inverted;
}

__gshared Channel[num_hw_pwm] channels;

uint load(uint address)
    => volatileLoad(cast(uint*)address);

void store(uint address, uint value)
    => volatileStore(cast(uint*)address, value);

uint group(uint port)
    => 0x0080_2B00 + (port >> 1) * 64;

// The even channel's clock gate feeds both independent counters in each pair.
uint gate(uint port)
    => 1u << (9 + (port & ~1u));

void enable_clock(uint port)
{
    store(icu, load(icu) | (1 << 7));
    store(icu + 4, load(icu + 4) & ~(1u << port));
    store(icu + 8, load(icu + 8) & ~gate(port));
}

uint control(uint port)
{
    // Keep the sibling's pending update until the period boundary. Only acknowledge our W1C flag.
    uint side = port & 1;
    uint sibling = 0xFFu << (8 * (side ^ 1));
    return (load(group(port)) & sibling) | (1u << (30 + side));
}

uint transition(ref const Channel channel, uint duty)
{
    uint active = cast(uint)((ulong(channel.ticks) * duty + channel.period / 2) / channel.period);
    return channel.inverted ? channel.ticks - active : active;
}

void configure(uint port, uint duty)
{
    immutable base = group(port);
    immutable side = port & 1;
    immutable t1 = base + 4 + side * 16;
    immutable high = transition(channels[port], duty);
    store(t1, high);
    store(t1 + 4, 0);
    store(t1 + 8, 0);
    store(t1 + 12, channels[port].ticks);
    enum mode = 1, enable = 8, initial_high = 64, update = 128;
    immutable bits = mode | enable | update | (high ? initial_high : 0);
    store(base, control(port) | (bits << (side * 8)));
}

void stop(uint port)
{
    store(group(port), control(port));
    channels[port] = Channel.init;
    if (!channels[port ^ 1].period)
        store(icu + 8, load(icu + 8) | gate(port));
}

unittest
{
    Channel c = Channel(26_000, 100, false);
    assert(transition(c, 0) == 0 && transition(c, 25) == 6500 && transition(c, 100) == 26_000);
    c.inverted = true;
    assert(transition(c, 0) == 26_000 && transition(c, 25) == 19_500 && transition(c, 100) == 0);
    assert(pwm_hw_reaches(4, GpioLine(0, 24)) && !pwm_hw_reaches(5, GpioLine(0, 24)));
}
