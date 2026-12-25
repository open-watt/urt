// BK7258 GPIO: a register per pin holds its level and mode, and the system controller a 4-bit function select.
module urt.driver.bk7258.gpio;

import urt.driver.bk7258 : SysReg, reg_read, reg_write, sys_read, sys_write;
import urt.driver.gpio : DriveMode, Pull;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint num_gpio = 56;
enum bool has_pull_up = true;
enum bool has_pull_down = true;
enum bool has_open_drain = false;
enum bool has_pin_function_muxing = true;
enum bool has_gpio_sampler = false;

uint gpio_count() => num_gpio;

void gpio_output_init(uint pin, bool initial = false, DriveMode mode = DriveMode.push_pull)
{
    assert(mode == DriveMode.push_pull);
    configure(pin, initial ? output_level : 0);
}

void gpio_input_init(uint pin, Pull pull = Pull.none)
{
    configure(pin, output_disable | input_enable | pull_bits(pull));
}

void gpio_output_set(uint pin, bool value)
{
    auto guard = irq_critical();
    immutable addr = pad(pin);
    reg_write(addr, (reg_read(addr) & ~output_level) | (value ? output_level : 0));
}

void gpio_output_toggle(uint pin)
{
    auto guard = irq_critical();
    immutable addr = pad(pin);
    reg_write(addr, reg_read(addr) ^ output_level);
}

bool gpio_input_read(uint pin)
    => (reg_read(pad(pin)) & input_level) != 0;

void gpio_set_pull(uint pin, Pull pull)
{
    auto guard = irq_critical();
    immutable addr = pad(pin);
    reg_write(addr, (reg_read(addr) & ~(pull_enable | pull_up)) | pull_bits(pull));
}

void gpio_release(uint pin)
{
    configure(pin, output_disable);
}

void gpio_set_function(uint pin, uint function_id, Pull pull = Pull.none, DriveMode mode = DriveMode.push_pull)
{
    assert(function_id < 8 && mode == DriveMode.push_pull);
    {
        auto guard = irq_critical();
        immutable reg = SysReg.pin_function + pin / 8, shift = pin % 8 * 4;
        sys_write(reg, (sys_read(reg) & ~(0xfu << shift)) | function_id << shift);
    }
    configure(pin, output_disable | peripheral | pull_bits(pull));
}

private:

enum : uint
{
    input_level    = 1 << 0,
    output_level   = 1 << 1,
    input_enable   = 1 << 2,
    output_disable = 1 << 3,
    pull_up        = 1 << 4,
    pull_enable    = 1 << 5,
    peripheral     = 1 << 6,
    drive          = 3 << 8,
}

uint pad(uint pin)
{
    assert(pin < num_gpio);
    return 0x4400_0400 + pin * 4;
}

uint pull_bits(Pull pull)
    => pull == Pull.none ? 0 : pull_enable | (pull == Pull.up ? pull_up : 0);

void configure(uint pin, uint mode)
{
    auto guard = irq_critical();
    immutable addr = pad(pin);
    reg_write(addr, (reg_read(addr) & drive) | mode);
}
