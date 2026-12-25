// Beken BK7258: three Cortex-M33 cores, of which uRT runs on CPU0; the others stay powered down. Register names and the
// analog values follow the vendor SDK, middleware/soc/bk7258 (sys_hal_early_init and the clock switch in sys_hal.c).
module urt.driver.bk7258;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum uint cpu_hz = 240_000_000;
version (BK7239N)
    enum uint xtal_hz = 40_000_000;
else
    enum uint xtal_hz = 26_000_000;

package(urt.driver.bk7258):

enum uint sys_base = 0x4401_0000;
enum uint pmu_base = 0x4400_0000;

// System controller word registers.
enum SysReg : uint
{
    clock_div1 = 0x08,
    clock_div2 = 0x09,
    clock_div3 = 0x0a,
    clock_enable = 0x0c,
    power = 0x10,
    irq_enable = 0x20,      // CPU0, two words
    pin_function = 0x30,    // 4 bits a pin, 8 pins a word
    analog_busy = 0x3a,
    analog = 0x40,
}

// Always inline: code in SRAM uses these while the flash cannot be fetched from.
pragma(inline, true):

uint reg_read(uint addr)
    => volatileLoad(cast(uint*)addr);

void reg_write(uint addr, uint value)
{
    volatileStore(cast(uint*)addr, value);
}

uint sys_read(uint reg)
    => reg_read(sys_base + reg * 4);

void sys_write(uint reg, uint value)
{
    reg_write(sys_base + reg * 4, value);
}

pragma(inline):

// Before any interrupt is on.
extern(C) void bk7258_init()
{
    import urt.driver.bk7258.flash : fast_reads_enable;
    import urt.driver.bk7258.reset : latch_reset_cause;
    import urt.driver.bk7258.timer : timer_compare_arm, timer_init;
    import urt.driver.bk7258.uart : console_init;
    version (BK7239N)
        import urt.driver.bk7258.bk7239n : analog_init, clock_init;

    console_init();
    latch_reset_cause();
    version (BK7258Wlan)
        sram_uncache();
    data_cache_enable();
    timer_init();
    analog_init();
    clock_init();
    fast_reads_enable();
    // The controller gates each line ahead of the NVIC; uRT masks in the NVIC alone.
    sys_write(SysReg.irq_enable, ~0u);
    sys_write(SysReg.irq_enable + 1, ~0u);
    timer_compare_arm(ulong.max);   // samples the cycle counter from here on
}

// The word crosses to the analog die serially.
void analog_write(uint reg, uint value)
{
    sys_write(SysReg.analog + reg, value);
    while (sys_read(SysReg.analog_busy) & (1u << reg))
    {}
}

uint analog_read(uint reg)
    => sys_read(SysReg.analog + reg);


private:

// The radio's DMA does not see the data cache, and the vendor's drivers do not maintain it.
version (BK7258Wlan) void sram_uncache()
{
    version (BK7239N)
        enum uint sram_last = 0x2807_ffe0;
    else
        enum uint sram_last = 0x2809_ffe0;
    enum uint mpu_control = 0xe000_ed94, mpu_region = 0xe000_ed98, mpu_base = 0xe000_ed9c, mpu_limit = 0xe000_eda0;
    enum uint mpu_attributes = 0xe000_edc0, uncached = 0x44;
    enum uint read_write = 1 << 1, enable = 1, others_default = 1 << 2;

    reg_write(mpu_region, 0);
    reg_write(mpu_attributes, uncached);
    reg_write(mpu_base, 0x2800_0000 | read_write);
    reg_write(mpu_limit, sram_last | enable);
    reg_write(mpu_control, others_default | enable);
    asm nothrow @nogc { "dsb sy; isb" ::: "memory"; }
}

void data_cache_enable()
{
    enum uint ccr = 0xe000_ed14, ccsidr = 0xe000_ed80, csselr = 0xe000_ed84, dcisw = 0xe000_ef60;
    enum uint data_cache = 1 << 16;

    if (reg_read(ccr) & data_cache)
        return;
    reg_write(csselr, 0);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    immutable geometry = reg_read(ccsidr);
    immutable sets = (geometry >> 13 & 0x7fff) + 1, ways = (geometry >> 3 & 0x3ff) + 1;
    immutable line_shift = (geometry & 7) + 4;
    uint way_shift = 32;
    for (uint n = ways - 1; n; n >>= 1)
        --way_shift;
    foreach (set; 0 .. sets)
        foreach (way; 0 .. ways)
            reg_write(dcisw, way << (way_shift & 31) | set << line_shift);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    reg_write(ccr, reg_read(ccr) | data_cache);
    asm nothrow @nogc { "dsb sy; isb" ::: "memory"; }
}

version (BK7239N) {}
else:

struct AnalogReg
{
    ubyte reg;
    uint value;
}

void analog_init()
{
    static immutable AnalogReg[3] first = [
        AnalogReg(0, 0xF130_5B56), AnalogReg(2, 0x7E00_3450), AnalogReg(3, 0xC5F0_0B88),
    ];
    // Regulator settings for the parts in production, chip id 0x23A4_xxxx. The vendor lists other values for earlier
    // and later masks, which this port has not run on.
    static immutable AnalogReg[7] latched = [
        AnalogReg(8, 0x57E6_2F26), AnalogReg(9, 0x787B_C8A4 | analog9_latch), AnalogReg(10, 0xC3D5_43A7),
        AnalogReg(11, 0xB47E_99F8), AnalogReg(12, 0xB47E_CF20), AnalogReg(13, 0x7270_70EE), AnalogReg(25, 0x0961_FAA4),
    ];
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
    import urt.driver.bk7258.timer : cycles;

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

enum uint analog9_latch = 1 << 9;
