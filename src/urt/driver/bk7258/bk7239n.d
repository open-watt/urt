// What the BK7239N starts differently. The analog values are the settings block the vendor SDK puts in front of its
// application (sys_persist_config.csv), and the steps are sys_hal_early_init in its sys_hal.c.
module urt.driver.bk7258.bk7239n;

version (BK7239N):

import urt.driver.bk7258;
import urt.driver.bk7258.timer : cycles;

nothrow @nogc:

package(urt.driver.bk7258):

void analog_init()
{
    static immutable uint[16] settings = [
        0x1D21_97E0, 0xC02E_FA00, 0xFFC9_2536, 0xFDFC_0B64, 0x4001_0000, 0x8407_AF60, 0x8008_8100, 0x57E6_57C6,
        0xF87C_72E4, 0xB55D_1327, 0xF7EE_B89A, 0x0000_0000, 0x0010_0000, 0x0008_0000, 0x00A8_0008, 0x5288_09F6,
    ];
    enum uint keep7 = 3 << 16 | 1 << 3;     // the supply monitor, as the boot ROM set it

    foreach (uint reg; 0 .. 9)
    {
        uint value = settings[reg];
        if (reg == 7)
            value = (value & ~keep7) | (analog_read(7) & keep7);
        analog_write(reg, value);
    }
    latch(true);
    foreach (uint reg; 9 .. 16)
        analog_write(reg, settings[reg]);
    latch(false);
}

// The bootloader leaves the core on the 480 MHz PLL divided by four.
void clock_init()
{
    pll_calibrate();

    enum uint core_volts = 0xf << 16, volts_0v95 = 0xe << 16;
    latch(true);
    analog_write(8, (analog_read(8) & ~core_volts) | volts_0v95);
    latch(false);
    delay_us(50);

    enum uint core_divider = 0xf;
    sys_write(SysReg.clock_div1, (sys_read(SysReg.clock_div1) & ~core_divider) | (480_000_000 / cpu_hz - 1));
}


private:

enum uint analog8_latch = 1 << 9;

void latch(bool open)
{
    analog_write(8, (analog_read(8) & ~analog8_latch) | (open ? analog8_latch : 0));
}

// Lets the PLL find its band, then holds it there.
void pll_calibrate()
{
    enum uint detector_off = 1 << 11, trigger = 1 << 15, manual = 1 << 16, band = 0x7f << 1;
    enum uint pll_state = pmu_base + 0x7d * 4;

    analog_write(0, analog_read(0) | detector_off);
    analog_write(1, analog_read(1) & ~manual);
    delay_us(20);
    foreach (_; 0 .. 2)
    {
        analog_write(1, analog_read(1) & ~trigger);
        delay_us(200);
        analog_write(1, analog_read(1) | trigger);
        delay_us(200);
    }
    immutable found = reg_read(pll_state) >> 14 & 0x7f;
    analog_write(1, (analog_read(1) & ~band) | found << 1 | manual);
    analog_write(0, analog_read(0) & ~detector_off);
}

// At least this long: the core runs at no more than cpu_hz here.
void delay_us(uint us)
{
    immutable start = cycles();
    while (cycles() - start < us * (cpu_hz / 1_000_000))
    {}
}
