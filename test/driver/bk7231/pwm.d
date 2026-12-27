// Exercise the public PWM allocation path over the BK7238 GPIO registers.
module fixture;

import model.line : Registers;
import urt.driver.gpio : GpioLine;
import urt.driver.pwm : Pwm, PwmConfig, pwm_open, pwm_close, is_hardware;

nothrow @nogc:

extern(C) void app_init_drivers()
{
}

uint mmio_read(size_t addr)
    => regs.get(addr);

void mmio_write(size_t addr, uint value)
{
    regs.set(addr, value);
}

int main()
{
    enum gpio = 0x0080_2800;
    enum low = gpio + 0x80;
    enum high = gpio + 0xB8;
    enum seed = 0xAAAA_AAAAu;
    regs.set(low, seed);
    regs.set(high, seed);

    Pwm a, b;
    PwmConfig cfg = PwmConfig(GpioLine(0, 6), 1000, 100, 25);
    assert(pwm_open(a, 0, cfg) && a.is_hardware);
    assert(regs.get(gpio + 6 * 4) == 0x48);
    assert(regs.get(low) == 0xAAAA_9AAA && regs.get(high) == seed);

    cfg.output = GpioLine(0, 24);
    assert(pwm_open(b, 4, cfg) && b.is_hardware);
    assert(regs.get(gpio + 24 * 4) == 0x48);
    assert(regs.get(low) == 0xAAAA_9AAA && regs.get(high) == 0xAAA9_AAAA);

    pwm_close(b);
    assert(regs.get(gpio + 24 * 4) == 0x08 && regs.get(gpio + 6 * 4) == 0x48);
    pwm_close(a);
    assert(regs.get(gpio + 6 * 4) == 0x08);
    return 0;
}

private __gshared Registers regs;
