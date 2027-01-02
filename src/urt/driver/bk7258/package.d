// Beken BK7258 and BK7239N. uRT runs on the BK7258's CPU0 and leaves its other two Cortex-M33 cores powered down; the
// BK7239N has one core, without an FPU. Register names follow the vendor SDK, middleware/soc/<chip>.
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
    else
    {
        import urt.driver.bk7258.bk7258 : analog_init, clock_init;
        import urt.driver.bk7258.flash : protection_restore;
    }

    console_init();
    latch_reset_cause();
    sram_uncache();
    data_cache_enable();
    timer_init();
    analog_init();
    clock_init();
    version (BK7239N) {}
    else
        protection_restore();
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
void sram_uncache()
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
