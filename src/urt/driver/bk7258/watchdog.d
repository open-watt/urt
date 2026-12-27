// The CPU's watchdog, which counts the 32 kHz clock divided by 16. It interrupts first and resets the chip a few
// milliseconds later.
module urt.driver.bk7258.watchdog;

import urt.driver.bk7258.reset : watchdog_enable, watchdog_write;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint wdt_max_ms = 0xffff / ticks_per_ms;

void wdt_start(uint timeout_ms)
{
    watchdog_enable();
    set_period(timeout_ms);
}

void wdt_feed()
{
    auto guard = irq_critical();
    watchdog_write(_period);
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

enum uint ticks_per_ms = 2, report_ms = 1000;

__gshared uint _period;

void set_period(uint ms)
{
    _period = (ms < 1 ? 1 : ms < wdt_max_ms ? ms : wdt_max_ms) * ticks_per_ms;
    wdt_feed();
}
