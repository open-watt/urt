// The CPU's watchdog, which counts the 32 kHz clock divided by 16. It interrupts first and resets the chip a few
// milliseconds later.
module urt.driver.bk7258.watchdog;

import urt.driver.bk7258 : pmu_base, reg_read, reg_write, SysReg, sys_read, sys_write;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint wdt_max_ms = 0xffff / ticks_per_ms;

void wdt_start(uint timeout_ms)
{
    // The domains the reset reaches, as the vendor selects them.
    enum uint reset_select = pmu_base + 0x02 * 4;
    version (BK7239N)
        reg_write(reset_select, (reg_read(reset_select) & ~0x07) | 0x06);
    else
        reg_write(reset_select, (reg_read(reset_select) & ~0x3f) | 0x26);

    sys_write(SysReg.clock_div3, sys_read(SysReg.clock_div3) | 0x3 << 2);
    sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) | 1u << 31);
    reg_write(global_control, reg_read(global_control) | 0x1);
    set_period(timeout_ms);
}

void wdt_feed()
{
    // A write counts only as a pair.
    auto guard = irq_critical();
    reg_write(control, 0x5a_0000 | _period);
    reg_write(control, 0xa5_0000 | _period);
}

void wdt_stop()
{
    _period = 0;
    wdt_feed();
}

// For the interrupt it raises: puts off the reset long enough to report what was running.
void wdt_bitten()
{
    import urt.driver.bk7258.reset : latch_watchdog;

    set_period(report_ms);
    latch_watchdog();
}


private:

enum uint global_control = 0x4480_0000 + 0x02 * 4, control = 0x4480_0000 + 0x04 * 4;
enum uint ticks_per_ms = 2, report_ms = 1000;

__gshared uint _period;

void set_period(uint ms)
{
    _period = (ms < 1 ? 1 : ms < wdt_max_ms ? ms : wdt_max_ms) * ticks_per_ms;
    wdt_feed();
}
