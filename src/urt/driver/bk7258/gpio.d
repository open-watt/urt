// BK7258 and BK7239N GPIO: a register per pin holds its level, mode and, on the BK7239N, its function. The BK7258
// selects functions in the system controller, 4 bits a pin.
module urt.driver.bk7258.gpio;

import urt.driver.bk7258 : SysReg, reg_read, reg_write, sys_read, sys_write;
import urt.driver.gpio : DriveMode, GpioInterruptConfig, GpioInterruptTrigger, Pull, gpio_interrupt_dispatch;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable;
import urt.result : InternalResult, Result;

nothrow @nogc:

version (BK7239N)
    enum uint num_gpio = 24;
else
    enum uint num_gpio = 56;
enum bool has_pull_up = true;
enum bool has_pull_down = true;
enum bool has_open_drain = false;
enum bool has_pin_function_muxing = true;
enum bool has_gpio_sampler = false;
enum uint num_gpio_interrupts = 8;
enum uint test_gpio_line = 20;

uint gpio_count() => num_gpio;

void gpio_output_init(uint pin, bool initial = false, DriveMode mode = DriveMode.push_pull)
{
    assert(mode == DriveMode.push_pull);
    configure(pin, output_enable | (initial ? output_level : 0));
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
    assert(mode == DriveMode.push_pull);
    version (BK7239N)
    {
        assert(function_id < 0x5f);
        configure(pin, function_id << 24 | pull_bits(pull));
    }
    else
    {
        assert(function_id < 8);
        {
            auto guard = irq_critical();
            immutable reg = SysReg.pin_function + pin / 8, shift = pin % 8 * 4;
            sys_write(reg, (sys_read(reg) & ~(0xfu << shift)) | function_id << shift);
        }
        configure(pin, output_disable | peripheral | pull_bits(pull));
    }
}
Result gpio_interrupt_hw_open(uint port, ref const GpioInterruptConfig config)
{
    if (config.input.chip != 0 || config.input.line >= num_gpio)
        return InternalResult.unsupported;
    return line_irq_open(config.input.line, config.trigger, cast(ubyte)port);
}

void gpio_interrupt_hw_listen(uint port, bool on)
{
    import urt.driver.gpio : gpio_interrupt_line;

    auto guard = irq_critical();
    immutable line = gpio_interrupt_line(port).line, addr = pad(line);
    uint value = reg_read(addr);
    if (((value & interrupt_enable) != 0) == on)
        return;
    if (!on)
        reg_write(addr, value & ~interrupt_enable);
    clear_pending(line);
    if (on)
    {
        if (_change[line])
            value = (value & ~trigger_mask) | (gpio_input_read(line) ? trigger_low : trigger_high);
        reg_write(addr, value | interrupt_enable);
    }
}

void gpio_interrupt_hw_close(uint port, uint line)
{
    line_irq_close(line);
}

// Owners below link_owner are GpioInterrupt ports; link_owner | slot is an event link.
enum ubyte link_owner = 0x80;

// A callback may close a line from the ISR, so ownership and the pad change with interrupts off.
Result line_irq_open(uint line, GpioInterruptTrigger trigger, ubyte owner)
{
    auto guard = irq_critical();
    if (_owner[line] != no_owner)
        return InternalResult.already_exists;
    _owner[line] = owner;
    immutable addr = pad(line);
    uint value = (reg_read(addr) & ~(trigger_mask | interrupt_enable | function_mask)) | input_enable;
    reg_write(addr, value);
    // The pad has no both-edges trigger: a change waits for the level the line does not have.
    _change[line] = trigger == GpioInterruptTrigger.change;
    if (_change[line])
        value |= gpio_input_read(line) ? trigger_low : trigger_high;
    else
        value |= triggers[trigger];
    reg_write(addr, value);
    clear_pending(line);
    if (owner & link_owner)
        reg_write(addr, value | interrupt_enable);
    if (!_irq_hooked)
    {
        version (BK7239N)       // the pads work without their clock, their interrupts do not
            sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) | 1 << 7);
        irq_handler_set(gpio_irq, &gpio_irq_handler);
        irq_line_enable(gpio_irq);
        _irq_hooked = true;
    }
    return Result.success;
}

void line_irq_close(uint line)
{
    auto guard = irq_critical();
    reg_write(pad(line), reg_read(pad(line)) & ~interrupt_enable);
    clear_pending(line);
    _owner[line] = no_owner;
}


private:

enum : uint
{
    input_level    = 1 << 0,
    output_level   = 1 << 1,
    pull_up        = 1 << 4,
    pull_enable    = 1 << 5,
    drive          = 3 << 8,
    trigger_low    = 0 << 10,
    trigger_high   = 1 << 10,
    trigger_rise   = 2 << 10,
    trigger_fall   = 3 << 10,
    trigger_mask   = 3 << 10,
    interrupt_enable = 1 << 12,
    interrupt_clear  = 1 << 13,
}

// interrupt_status has a bit per pin, cleared in the pad.
version (BK7239N)
{
    // The pad selects among the functions of FUNC_CODE_xxx in the vendor's hal_io_matrix_types.h, any on any pin.
    enum uint pads = 0x4483_0100, interrupt_status = 0x4483_0300;
    enum uint function_mask = 0xff << 24, output_disable = 0, input_enable = 1 << 24, output_enable = 2 << 24;
}
else
{
    enum uint pads = 0x4400_0400, interrupt_status = 0x4400_0500;
    enum uint input_enable = 1 << 2, output_disable = 1 << 3, peripheral = 1 << 6, output_enable = 0;
    enum uint function_mask = input_enable;
}
enum uint gpio_irq = 55;
enum ubyte no_owner = 0xff;

static immutable uint[GpioInterruptTrigger.max + 1] triggers = [trigger_rise, trigger_fall, 0, trigger_high, trigger_low];

__gshared ubyte[num_gpio] _owner = no_owner;
__gshared bool[num_gpio] _change;
__gshared bool _irq_hooked;

uint pad(uint pin)
{
    assert(pin < num_gpio);
    return pads + pin * 4;
}

uint pull_bits(Pull pull)
    => pull == Pull.none ? 0 : pull_enable | (pull == Pull.up ? pull_up : 0);

void configure(uint pin, uint mode)
{
    auto guard = irq_critical();
    immutable addr = pad(pin);
    reg_write(addr, (reg_read(addr) & drive) | mode);
}

void clear_pending(uint line)
{
    immutable addr = pad(line), value = reg_read(addr);
    reg_write(addr, value | interrupt_clear);
    // The BK7239N holds the bit, and the line quiet with it.
    version (BK7239N)
        reg_write(addr, value & ~interrupt_clear);
}

void gpio_irq_handler(uint)
{
    import urt.internal.bitop : bsf;

    foreach (word; 0 .. (num_gpio + 31) / 32)
    {
        for (uint pending = reg_read(interrupt_status + word * 4); pending; pending &= pending - 1)
            line_fired(word * 32 + bsf(pending));
    }
}

void line_fired(uint line)
{
    // held through the dispatch, so a nested interrupt cannot reassign the line between the check and the call
    auto guard = irq_critical();
    if (!(reg_read(interrupt_status + line / 32 * 4) & 1u << line % 32))
        return;
    if (_change[line])
        reg_write(pad(line), reg_read(pad(line)) ^ trigger_high);
    clear_pending(line);
    immutable owner = _owner[line];
    if (owner == no_owner)
        return;
    if (owner & link_owner)
    {
        import urt.driver.gpio_links : link_fire;
        link_fire(owner & ~link_owner);
    }
    else
        gpio_interrupt_dispatch(owner);
}
