// The always-on watchdog, which counts milliseconds on the 32 kHz clock down to a reset of the whole chip. That clears
// SRAM, and looks the same as the reset pin afterwards.
module urt.driver.bk7258.watchdog;

import urt.driver.bk7258 : pmu_base, reg_read, reg_write;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint wdt_max_ms = 0xffff;

void wdt_start(uint timeout_ms)
{
    // The domains the reset reaches, as the vendor selects them.
    enum uint reset_select = pmu_base + 0x02 * 4;
    reg_write(reset_select, (reg_read(reset_select) & ~0x3f) | 0x26);
    _period = timeout_ms < 1 ? 1 : timeout_ms < wdt_max_ms ? timeout_ms : wdt_max_ms;
    wdt_feed();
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


private:

enum uint control = pmu_base + 0x600;

__gshared uint _period;
