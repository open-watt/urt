module urt.driver.bk7258.identity;

import urt.driver.bk7258 : SysReg, reg_read, sys_read, sys_write;
import urt.driver.irq : irq_critical;

nothrow @nogc:

// The device ID the factory burns in OTP; zero on a part without one.
ulong chip_unique_id()
{
    version (BK7239N)
        enum uint device_id = 0x5f8;
    else
        enum uint device_id = 0x3c0;

    otp_enable();
    return otp_read(device_id) | ulong(otp_read(device_id + 4)) << 32;
}

package(urt.driver.bk7258):

version (BK7239N)
    enum uint otp = 0x4b01_0000;
else
    enum uint otp = 0x4b10_0400;

uint otp_read(uint offset) => reg_read(otp + offset);

void otp_enable()
{
    import urt.driver.bk7258.timer : cycles, mtime_freq_hz;
    enum uint otp_clock = 1 << 15, power_down = 1 << 3;

    {
        auto guard = irq_critical();
        sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) | otp_clock);
        sys_write(SysReg.power, sys_read(SysReg.power) & ~power_down);
    }
    immutable start = cycles();
    while (cycles() - start < mtime_freq_hz / 100_000)
    {}
}
