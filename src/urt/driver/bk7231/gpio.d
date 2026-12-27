// BK7231 GPIO. One 32-bit config register per pin at GPIO_BASE + pin*4, holding
// both the pad level and the mode. Pin numbering is linear 0..31.
//
// The perial-mode mux selecting which peripheral takes a pin in second-function
// mode differs per chip: BK7231N and BK7238 have a 2-bit field per pin split across
// GPIO_FUNC_CFG (0..15) and GPIO_FUNC_CFG_2 (16..31); BK7231T has one bit per
// pin in GPIO_FUNC_CFG.
//
// Mode values are taken verbatim from the vendor gpio_config() switch, and the
// data bits from driver/gpio/gpio.h, rather than re-derived. Note bit 3 is named
// GCFG_OUTPUT_ENABLE_POS there but GMODE_OUTPUT writes 0x00, so it is active-low.
module urt.driver.bk7231.gpio;

import core.volatile : volatileLoad, volatileStore;

import urt.driver.gpio : Pull, DriveMode;

@nogc nothrow:


version (BK7231N) version = WideMux;
version (BK7238) version = WideMux;

version (BK7238) enum uint num_gpio = 29;
else enum uint num_gpio = 32;
enum bool has_pull_up = true;
enum bool has_pull_down = true;
enum bool has_open_drain = false;
enum bool has_pin_function_muxing = true;
enum bool has_gpio_sampler = false;


uint gpio_count() => num_gpio;

void gpio_output_init(uint pin, bool initial = false, DriveMode mode = DriveMode.push_pull)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");
    assert(mode == DriveMode.push_pull, "bk7231 gpio: open-drain not supported");

    reg_write(cfg_reg(pin), GMODE_OUTPUT | (initial ? GCFG_OUTPUT_BIT : 0));
}

void gpio_input_init(uint pin, Pull pull = Pull.none)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");

    reg_write(cfg_reg(pin), input_mode(pull));
}

void gpio_output_set(uint pin, bool value)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");

    uint cfg = reg_read(cfg_reg(pin)) & ~GCFG_OUTPUT_BIT;
    reg_write(cfg_reg(pin), cfg | (value ? GCFG_OUTPUT_BIT : 0));
}

void gpio_output_toggle(uint pin)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");

    uint cfg = reg_read(cfg_reg(pin));
    reg_write(cfg_reg(pin), cfg ^ GCFG_OUTPUT_BIT);
}

bool gpio_input_read(uint pin)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");

    return (reg_read(cfg_reg(pin)) & GCFG_INPUT_BIT) != 0;
}

void gpio_set_pull(uint pin, Pull pull)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");

    uint cfg = reg_read(cfg_reg(pin)) & ~(GCFG_PULL_ENABLE_BIT | GCFG_PULL_MODE_BIT);
    reg_write(cfg_reg(pin), cfg | pull_bits(pull));
}

void gpio_release(uint pin)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");

    reg_write(cfg_reg(pin), GMODE_HIGH_Z);
}

void gpio_set_function(uint pin, uint function_id, Pull pull = Pull.none, DriveMode mode = DriveMode.push_pull)
{
    assert(pin < num_gpio, "bk7231 gpio: pin out of range");
    assert(mode == DriveMode.push_pull, "bk7231 gpio: open-drain not supported");

    reg_write(cfg_reg(pin), GMODE_SECOND_FUNC | pull_bits(pull));

    // The mux field differs per chip: N and BK7238 have 2 bits per pin split across FUNC_CFG/FUNC_CFG_2,
    // T has 1 bit per pin in FUNC_CFG (vendor gpio.c gpio_enable_second_function).
    version (WideMux)
    {
        assert(function_id < 4, "bk7231 gpio: perial mode is 2-bit (0..3)");
        uint regist = pin < 16 ? GPIO_FUNC_CFG : GPIO_FUNC_CFG_2;
        uint shift = (pin & 15) * 2;
        uint func_cfg = reg_read(regist);
        func_cfg &= ~(0x3u << shift);
        func_cfg |= (function_id & 0x3u) << shift;
        reg_write(regist, func_cfg);
    }
    else
    {
        assert(function_id < 2, "bk7231t gpio: one mux bit per pin (perial mode 0..1)");
        uint func_cfg = reg_read(GPIO_FUNC_CFG);
        if (function_id)
            func_cfg |= 1u << pin;
        else
            func_cfg &= ~(1u << pin);
        reg_write(GPIO_FUNC_CFG, func_cfg);
    }
}

pragma(inline, true) void gpio_pull_low(uint pin, bool low)
{
    reg_write(cfg_reg(pin), low ? GMODE_OUTPUT : GMODE_INPUT_PULLUP);
}

pragma(inline, true) bool gpio_pad_level(uint pin)
    => (reg_read(cfg_reg(pin)) & GCFG_INPUT_BIT) != 0;


version (BekenNative)
{
    import urt.driver.gpio : GpioInterruptConfig, GpioInterruptTrigger, gpio_interrupt_dispatch;
    import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable, irq_line_disable;
    import urt.result : Result, InternalResult;

    enum uint num_gpio_interrupts = 8;

    Result gpio_interrupt_hw_open(uint port, ref const GpioInterruptConfig config)
    {
        if (config.input.chip)
            return InternalResult.unsupported;
        return line_irq_open(config.input.line, config.trigger, cast(ubyte)port);
    }

    enum ubyte link_owner = 0x80;

    Result line_irq_open(uint pin, GpioInterruptTrigger trigger, ubyte owner)
    {
        if (pin >= num_gpio || !(input_pins & (1u << pin)))
            return InternalResult.unsupported;
        auto guard = irq_critical();
        if (opened & (1u << pin))
            return InternalResult.already_exists;
        // A previous owner may have left the pad armed. Clear it before taking the mux.
        listen_line(pin, false);
        if (!opened)
            irq_handler_set(gpio_irq, &handle_gpio);
        opened |= 1u << pin;
        owners[pin] = owner;
        triggers[pin] = trigger;
        immutable pad = reg_read(cfg_reg(pin));
        saved[pin] = cast(ubyte)pad;
        reg_write(cfg_reg(pin), GMODE_INPUT | (pad & (GCFG_PULL_ENABLE_BIT | GCFG_PULL_MODE_BIT)));
        if (owner & link_owner)
            listen_line(pin, true);
        else
            pins[owner] = cast(ubyte)pin;
        return Result.success;
    }

    void gpio_interrupt_hw_listen(uint port, bool listen)
    {
        auto guard = irq_critical();
        listen_line(pins[port], listen);
    }

    private void listen_line(uint pin, bool listen)
    {
        immutable bit = 1u << pin;
        delivering &= ~bit;
        reg_write(int_enable, reg_read(int_enable) & ~bit);
        if (listen)
            set_trigger(pin, triggers[pin]);
        reg_write(int_status, bit);
        if (listen)
        {
            // A high pad latches a rising edge as the synchronizer starts.
            // A rise while this first sample is pending coalesces with the latch.
            priming[pin] = triggers[pin] == GpioInterruptTrigger.rising && gpio_pad_level(pin);
            reg_write(int_enable, reg_read(int_enable) | bit);
            irq_line_enable(gpio_irq);
        }
    }

    void gpio_interrupt_hw_close(uint port, uint line)
    {
        line_irq_close(line);
    }

    void line_irq_close(uint line)
    {
        auto guard = irq_critical();
        listen_line(line, false);
        reg_write(cfg_reg(line), saved[line]);
        opened &= ~(1u << line);
        if (!opened)
        {
            irq_line_disable(gpio_irq);
            irq_handler_set(gpio_irq, null);
        }
    }

private:
    enum uint input_pins = 0x3 | (0x3F << 6) | (0xF << 14) | (0x1F << 20) | (1 << 26) | (1 << 28);
    enum uint gpio_irq = 7;
    enum uint int_enable = GPIO_BASE + 33 * 4;
    enum uint int_level = GPIO_BASE + 34 * 4;
    enum uint int_status = GPIO_BASE + 36 * 4;

    __gshared uint opened, delivering;
    __gshared bool[num_gpio] priming;
    __gshared ubyte[num_gpio_interrupts] pins;
    __gshared ubyte[num_gpio] owners, saved;
    __gshared GpioInterruptTrigger[num_gpio] triggers;

    void set_trigger(uint pin, GpioInterruptTrigger trigger)
    {
        immutable uint[5] modes = [2, 3, 0, 1, 0];
        immutable mode = trigger == GpioInterruptTrigger.change ? 2u + gpio_pad_level(pin) : modes[trigger];
        immutable address = int_level + (pin >> 4) * 4;
        immutable shift = (pin & 15) * 2;
        reg_write(address, (reg_read(address) & ~(3u << shift)) | (mode << shift));
    }

    void handle_gpio(uint)
    {
        import core.bitop : bsf;
        import urt.driver.gpio_links : link_fire;
        // Closing or rearming a sibling in a callback drops its old pending edge.
        delivering = reg_read(int_status) & reg_read(int_enable) & opened;
        reg_write(int_status, delivering);
        while (delivering)
        {
            immutable pin = bsf(delivering);
            delivering &= ~(1u << pin);
            if (priming[pin])
            {
                priming[pin] = false;
                continue;
            }
            // Only one polarity can be armed. Pulses shorter than the rearm time may coalesce.
            if (triggers[pin] == GpioInterruptTrigger.change)
                set_trigger(pin, triggers[pin]);
            immutable owner = owners[pin];
            if (owner & link_owner)
                link_fire(owner & ~link_owner);
            else
                gpio_interrupt_dispatch(owner);
        }
    }
}

private:

uint input_mode(Pull pull)
    => GMODE_INPUT | pull_bits(pull);

uint pull_bits(Pull pull)
{
    final switch (pull)
    {
        case Pull.up:   return GCFG_PULL_ENABLE_BIT | GCFG_PULL_MODE_BIT;
        case Pull.down: return GCFG_PULL_ENABLE_BIT;
        case Pull.none: return 0;
    }
}

uint cfg_reg(uint pin) => GPIO_BASE + pin * 4;

enum uint GPIO_BASE     = 0x0080_2800;
enum uint GPIO_FUNC_CFG   = GPIO_BASE + 32 * 4;
enum uint GPIO_FUNC_CFG_2 = GPIO_BASE + 46 * 4;   // BK7231N: pins 16..31, 2 bits each

// driver/gpio/gpio.h
enum uint GCFG_INPUT_BIT       = 1u << 0;
enum uint GCFG_OUTPUT_BIT      = 1u << 1;
enum uint GCFG_PULL_MODE_BIT   = 1u << 4;   // 1 = up
enum uint GCFG_PULL_ENABLE_BIT = 1u << 5;

// driver/gpio/gpio.c, gpio_config()
enum uint GMODE_OUTPUT              = 0x00;
enum uint GMODE_INPUT               = 0x0C;
enum uint GMODE_INPUT_PULLDOWN      = 0x2C;
enum uint GMODE_INPUT_PULLUP        = 0x3C;
enum uint GMODE_SECOND_FUNC         = 0x48;
enum uint GMODE_SECOND_FUNC_PULL_UP = 0x78;
enum uint GMODE_HIGH_Z              = 0x08;

uint reg_read(uint addr)
{
    return volatileLoad(cast(uint*)(cast(size_t)addr));
}

void reg_write(uint addr, uint val)
{
    volatileStore(cast(uint*)(cast(size_t)addr), val);
}
