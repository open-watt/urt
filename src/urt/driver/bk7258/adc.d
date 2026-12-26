// The 12-bit successive approximation ADC, sampling one channel into a FIFO that callers drain by polling: at the default
// rate a sample takes 6 us. It runs only during a read, for once its FIFO fills up only a reset helps. Channel 8 is the
// radio's test point and belongs to the Wi-Fi calibration.
module urt.driver.bk7258.adc;

import urt.driver.bk7258;
import urt.driver.irq : irq_critical;
import urt.time : getTime, msecs, usecs;

nothrow @nogc:

package(urt.driver.bk7258):

version (BK7239N)
{
    // This converter weighs its 16 comparisons by numbers the factory measured and burned in OTP.
    void sampler_start(uint channel, uint sample_hz, uint)
    {
        import urt.driver.bk7258.identity : otp_enable;

        enum uint reference = 7 << 28 | 1 << 25 | 1u << 31, buffers = 5 << 12, buffers_off = 1 << 1;
        {
            auto guard = irq_critical();
            sys_write(SysReg.power, sys_read(SysReg.power) & ~power_down);
            sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) | clock);
            analog_write(2, sys_read(SysReg.analog + 2) | reference);
            analog_write(5, (sys_read(SysReg.analog + 5) | buffers) & ~buffers_off);
        }
        otp_enable();
        immutable half_periods = xtal_hz / 2 / sample_hz;
        immutable divider = half_periods < 1 ? 0 : half_periods > 16 ? 15 : half_periods - 1;
        _control = calibrated | channel << 4 | continuous | 5 << 9 | divider << 12;
        reset();
    }

    private void reset()
    {
        import urt.driver.bk7258.identity : otp_read;

        reg_write(adc_base + global, 0);
        settle();
        reg_write(adc_base + global, 1);
        settle();
        foreach (uint i; 0 .. 16)
            reg_write(adc_base + weights + i * 4, otp_read(factory_weights + i * 4) & 0xff_ffff);
        reg_write(adc_base + gain, 0xff);
        reg_write(adc_base + offset, 1);
        reg_write(adc_base + control, _control);
    }
}
else
{
    void sampler_start(uint channel, uint sample_hz, uint steady)
    {
        enum uint analog_value = 3u << 25 | unbuffered | 2 << 13 | 2 << 11 | 2 << 9;

        {
            auto guard = irq_critical();
            sys_write(SysReg.power, sys_read(SysReg.power) & ~power_down);
            sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) | clock);
            sys_write(SysReg.clock_div1, sys_read(SysReg.clock_div1) & ~clock_from_pll);
            // Reference and comparator currents; the low byte trims the crystal and bits 16-18 are left alone.
            analog_write(2, (sys_read(SysReg.analog + 2) & 0x0007_01ff) | analog_value);
        }
        _steady = steady & 7;
        _control = continuous | channel << 3 | (xtal_hz / 2 / sample_hz - 1) << 9;
        reset();
    }

    private void reset()
    {
        reg_write(adc_base + global, 1);
        settle();
        reg_write(adc_base + saturation, 3 | 1 << 2);
        reg_write(adc_base + steady_control, 31 | _steady << 5 | bypass_calibration);
        reg_write(adc_base + control, _control);
    }
}

bool sampler_read(ushort[] samples, uint timeout_ms)
{
    scope(exit) reg_write(adc_base + control, _control);
    drain();
    immutable start = getTime();
    reg_write(adc_base + control, _control | enable);
    foreach (ref sample; samples)
    {
        for (uint s; (s = reg_read(adc_base + state)) & fifo_empty; )
        {
            if (getTime() - start > timeout_ms.msecs)
                return false;
            if (s & fifo_full)
            {
                reset();
                reg_write(adc_base + control, _control | enable);
            }
        }
        sample = cast(ushort)reg_read(adc_base + data);
    }
    return true;
}

void sampler_stop()
{
    reg_write(adc_base + control, 0);
    drain();
    auto guard = irq_critical();
    version (BK7239N) {}
    else
        analog_write(2, sys_read(SysReg.analog + 2) & ~unbuffered);
    sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) & ~clock);
}


private:

enum uint adc_base = 0x4589_0000;
enum uint clock = 1 << 5, power_down = 1 << 4;
version (BK7239N)
{
    enum uint global = 0x08, control = 0x10, gain = 0x14, offset = 0x18, weights = 0x1c, data = 0x60, state = 0x64;
    enum uint enable = 1 << 0, calibrated = 1 << 2, continuous = 1 << 8, fifo_empty = 1 << 1, fifo_full = 1 << 0;
    enum uint factory_weights = 0x59c;
}
else
{
    enum uint global = 0x08, control = 0x10, steady_control = 0x18, saturation = 0x1c, data = 0x20, state = control;
    enum uint continuous = 3, enable = 1 << 2, fifo_empty = 1 << 30, fifo_full = 1u << 31, bypass_calibration = 1 << 10;
    enum uint clock_from_pll = 1 << 17, unbuffered = 1 << 15;
}

__gshared uint _control;
version (BK7239N) {}
else
    __gshared uint _steady;

// Writes in the first cycle of the converter's clock after a reset are lost, and it then never starts.
void settle()
{
    immutable reset = getTime();
    while (getTime() - reset < 2.usecs) {}
}

void drain()
{
    foreach (_; 0 .. 64)
    {
        if (reg_read(adc_base + state) & fifo_empty)
            return;
        reg_read(adc_base + data);
    }
}
