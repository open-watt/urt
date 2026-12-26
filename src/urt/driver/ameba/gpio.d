module urt.driver.ameba.gpio;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.gpio : DriveMode, Pull;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint num_gpio = 64;
enum bool has_pull_up = true;
enum bool has_pull_down = true;
enum bool has_open_drain = false;
enum bool has_pin_function_muxing = true;
enum bool has_gpio_sampler = false;

uint gpio_count() => num_gpio;

void gpio_output_init(uint pin, bool initial = false, DriveMode mode = DriveMode.push_pull)
{
    assert(mode == DriveMode.push_pull);
    auto guard = irq_critical();
    enable_port();
    set_bit(port(pin), pin, initial);
    configure_pad(pin, 0, Pull.none);
    set_bit(port(pin) + 4, pin, true);
}

void gpio_input_init(uint pin, Pull pull = Pull.none)
{
    auto guard = irq_critical();
    enable_port();
    set_bit(port(pin) + 4, pin, false);
    configure_pad(pin, 0, pull);
}

void gpio_output_set(uint pin, bool value)
{
    auto guard = irq_critical();
    set_bit(port(pin), pin, value);
}

void gpio_output_toggle(uint pin)
{
    auto guard = irq_critical();
    immutable addr = port(pin);
    write(addr, read(addr) ^ (1u << (pin & 31)));
}

bool gpio_input_read(uint pin) => (read(port(pin) + 0x50) & (1u << (pin & 31))) != 0;

void gpio_set_pull(uint pin, Pull pull)
{
    auto guard = irq_critical();
    immutable addr = pad(pin);
    write(addr, (read(addr) & ~pull_mask) | (uint(pull) << 8));
}

// A shut-down pad has its input and output buffers off.
void gpio_pad_shutdown(uint pin, bool off)
{
    auto guard = irq_critical();
    immutable addr = pad(pin);
    write(addr, (read(addr) & ~shutdown) | (off ? shutdown : 0));
}

void gpio_release(uint pin)
{
    gpio_input_init(pin);
}

void gpio_set_function(uint pin, uint function_id, Pull pull = Pull.none, DriveMode mode = DriveMode.push_pull)
{
    assert(function_id <= function_mask && mode == DriveMode.push_pull);
    auto guard = irq_critical();
    configure_pad(pin, function_id, pull);
}

private:

void configure_pad(uint pin, uint function_id, Pull pull)
{
    immutable addr = pad(pin);
    immutable keep = read(addr) & ~(shutdown | pull_mask | function_mask);
    write(addr, keep | (uint(pull) << 8) | function_id);
}

enum uint shutdown = 1u << 15;
enum uint pull_mask = 3u << 8;
enum uint function_mask = 0x1f;
enum uint gpio_enable = 1u << 20;

uint port(uint pin)
{
    assert(pin < num_gpio);
    return 0x48014000 + (pin >> 5) * 0x400;
}

uint pad(uint pin)
{
    assert(pin < num_gpio);
    return 0x48000400 + pin * 4;
}

void enable_port()
{
    write(0x4800020c, read(0x4800020c) | gpio_enable);
    write(0x48000214, read(0x48000214) | gpio_enable);
}

void set_bit(uint addr, uint pin, bool value)
{
    immutable bit = 1u << (pin & 31);
    write(addr, (read(addr) & ~bit) | (value ? bit : 0));
}

uint read(uint addr) => volatileLoad(cast(uint*)addr);

void write(uint addr, uint value)
{
    volatileStore(cast(uint*)addr, value);
}
