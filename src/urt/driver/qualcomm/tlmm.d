module urt.driver.qualcomm.tlmm;

import urt.driver.gpio : DriveMode, Pull;
import urt.driver.irq : irq_critical;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

version (IPQ4018) enum uint num_gpio = 100;
else enum uint num_gpio = 80;
enum bool has_pull_up = true;
enum bool has_pull_down = true;
enum bool has_open_drain = false;
enum bool has_pin_function_muxing = true;
enum bool has_gpio_sampler = false;

uint gpio_count() => num_gpio;

void gpio_input_init(uint pin, Pull pull = Pull.none)
{
    auto guard = irq_critical();
    change(pin, control, output_enable | mux_mask | pull_mask, pull_bits(pull));
}

void gpio_output_init(uint pin, bool initial = false, DriveMode mode = DriveMode.push_pull)
{
    assert(mode == DriveMode.push_pull, "TLMM GPIO supports push-pull output");
    auto guard = irq_critical();
    change(pin, control, output_enable, 0);
    change(pin, data, output_bit, initial ? output_bit : 0);
    change(pin, control, mux_mask | pull_mask, output_enable);
}

void gpio_output_set(uint pin, bool value)
{
    auto guard = irq_critical();
    change(pin, data, output_bit, value ? output_bit : 0);
}

void gpio_output_toggle(uint pin)
{
    auto guard = irq_critical();
    auto data_register = address(pin, data);
    volatileStore(data_register, volatileLoad(data_register) ^ output_bit);
}

bool gpio_input_read(uint pin) => (volatileLoad(address(pin, data)) & 1) != 0;

void gpio_set_pull(uint pin, Pull pull)
{
    auto guard = irq_critical();
    change(pin, control, pull_mask, pull_bits(pull));
}

void gpio_release(uint pin)
{
    gpio_input_init(pin);
}

void gpio_set_function(uint pin, uint function_id, Pull pull = Pull.none, DriveMode mode = DriveMode.push_pull)
{
    assert(function_id <= 15 && mode == DriveMode.push_pull);
    auto guard = irq_critical();
    change(pin, control, output_enable | mux_mask | pull_mask, (function_id << 2) | pull_bits(pull));
}

uint gpio_save(uint pin) => volatileLoad(address(pin, control));

void gpio_restore(uint pin, uint saved)
{
    volatileStore(address(pin, control), saved);
}

private:

// IPQ4019 and IPQ6018 TLMM, as described by the Linux pinctrl drivers.
enum size_t tlmm = 0x0100_0000;
enum uint control = 0, data = 4;
enum uint pull_mask = 3, mux_mask = 15 << 2, output_enable = 1 << 9, output_bit = 1 << 1;

uint* address(uint pin, uint reg)
{
    assert(pin < num_gpio);
    return cast(uint*)(tlmm + 0x1000 * pin + reg);
}

uint pull_bits(Pull pull) => pull == Pull.up ? 3 : pull == Pull.down ? 1 : 0;

void change(uint pin, uint reg, uint clear, uint set)
{
    auto location = address(pin, reg);
    volatileStore(location, (volatileLoad(location) & ~clear) | set);
}
