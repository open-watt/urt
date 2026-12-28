// Exercise the public PWM allocation path over the BK7238 GPIO registers.
module fixture;

import model.line : Registers;
import urt.driver.gpio : GpioLine;
import urt.driver.pwm : Pwm, PwmConfig, pwm_open, pwm_set_duty, pwm_close, is_hardware;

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
    paired_updates(0);
    paired_updates(1);
    return 0;
}

private:

__gshared Registers regs;

void paired_updates(uint first)
{
    enum ctrl = 0x0080_2B80;
    enum clock_gate = 0x0080_2008;
    enum pair_gate = 1u << 13;
    enum status = 0xC000_0000u;
    enum update = 0x8080;
    uint second = first ^ 1;
    Pwm[2] pair;
    PwmConfig cfg = PwmConfig(GpioLine(0, 24), 4000, 256, 0, true);
    assert(pwm_open(pair[0], 4, cfg));
    cfg.output.line = 26;
    assert(pwm_open(pair[1], 5, cfg));

    // Model a period boundary, then two writes before the next latch.
    regs.set(ctrl, (regs.get(ctrl) & ~update) | status);
    assert(pwm_set_duty(pair[first], 128));
    assert(regs.get(ctrl) == (0x4949 | (0x80u << (8 * first)) | (1u << (30 + first))));
    assert(pwm_set_duty(pair[second], 256));
    uint pending = 0xC9u << (8 * first);
    assert(regs.get(ctrl) == (pending | (0x89u << (8 * second)) | (1u << (30 + second))));
    assert(pwm_set_duty(pair[second], 64));
    assert(regs.get(ctrl) == (0xC9C9 | (1u << (30 + second))));
    assert(regs.get(ctrl + 4 + 16 * first) == 3250);
    assert(regs.get(ctrl + 4 + 16 * second) == 4875);

    regs.set(ctrl, regs.get(ctrl) | status);
    pwm_close(pair[second]);
    assert(regs.get(ctrl) == (pending | (1u << (30 + second))));
    assert(!(regs.get(clock_gate) & pair_gate));
    pwm_close(pair[first]);
    assert(regs.get(ctrl) == (1u << (30 + first)));
    assert(regs.get(clock_gate) & pair_gate);
}
