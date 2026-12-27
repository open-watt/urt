// How the BK7258 starts its regulators and clock. The analog values and their order are sys_hal_early_init in the
// vendor's sys_hal.c.
module urt.driver.bk7258.bk7258;

version (BK7239N) {}
else:

import urt.driver.bk7258;
import urt.driver.bk7258.timer : cycles;

nothrow @nogc:

package(urt.driver.bk7258):

void analog_init()
{
    import urt.driver.bk7258.uart : uart0_hw_puts;

    static immutable AnalogReg[3] first = [
        AnalogReg(0, 0xF130_5B56), AnalogReg(2, 0x7E00_3450), AnalogReg(3, 0xC5F0_0B88),
    ];
    // The vendor has other regulator settings for the other revisions, which this port has not run on.
    enum uint chip_id = pmu_base + 0x7c * 4, supported = 0x23A4;
    static immutable AnalogReg[7] latched = [
        AnalogReg(8, 0x57E6_2F26), AnalogReg(9, 0x787B_C8A4 | analog9_latch), AnalogReg(10, 0xC3D5_43A7),
        AnalogReg(11, 0xB47E_99F8), AnalogReg(12, 0xB47E_CF20), AnalogReg(13, 0x7270_70EE), AnalogReg(25, 0x0961_FAA4),
    ];
    if (reg_read(chip_id) >> 16 != supported)
    {
        uart0_hw_puts("unsupported BK7258 revision\r\n");
        for (;;)
        {}
    }
    analog_write(5, (analog_read(5) & ~(1u << 13)) | 0x2c);
    foreach (ref r; first)
        analog_write(r.reg, r.value);
    analog_write(9, analog_read(9) | analog9_latch);
    foreach (ref r; latched)
        analog_write(r.reg, r.value);
    analog_write(9, analog_read(9) & ~analog9_latch);
}

// The bootloader leaves the core on the 480 MHz PLL divided by four.
void clock_init()
{
    enum uint core_volts = 0xf << 16, volts_0v925 = 0xd << 16;
    analog_write(9, analog_read(9) | analog9_latch);
    analog_write(9, (analog_read(9) & ~core_volts) | volts_0v925);
    analog_write(9, analog_read(9) & ~analog9_latch);
    immutable start = cycles();
    while (cycles() - start < cpu_hz / 20_000)
    {}

    enum uint core_divider = 0xf;
    sys_write(SysReg.clock_div1, (sys_read(SysReg.clock_div1) & ~core_divider) | (480_000_000 / cpu_hz - 1));
}


private:

enum uint analog9_latch = 1 << 9;

struct AnalogReg
{
    ubyte reg;
    uint value;
}
