module urt.driver.bk7231.watchdog;

version (BekenNative):

import core.volatile;
import urt.driver.bk7231.irq : interrupted_pc;
import urt.driver.timer : TimerRequest, oneshot_set, timer_cancel;
import urt.time : get_time, usecs;
import urt.driver.bk7231.uart : uart0_hw_puts;
import urt.driver.irq : irq_critical;

nothrow @nogc:

void wdt_start(uint timeout_ms)
{
    assert(timeout_ms && timeout_ms <= ushort.max);
    auto guard = irq_critical();
    auto clock = cast(uint*)clock_power_down;
    volatileStore(clock, volatileLoad(clock) & ~gate);
    period = timeout_ms;
    wdt_feed();
}

void wdt_feed()
{
    auto guard = irq_critical();
    if (!period)
        return;
    auto control = cast(uint*)0x0080_2900;
    volatileStore(control, 0x005A_0000 | period);
    volatileStore(control, 0x00A5_0000 | period);
    oneshot_set(warning, get_time().ticks + usecs(period * 750).ticks, &warn);
}

void wdt_stop()
{
    auto guard = irq_critical();
    auto clock = cast(uint*)clock_power_down;
    volatileStore(clock, volatileLoad(clock) | gate);
    period = 0;
    timer_cancel(warning);
}

private:

enum uint clock_power_down = 0x0080_2008;
enum uint gate = 1 << 8;
__gshared TimerRequest warning;
__gshared uint period;

void warn(void*)
{
    char[8] pc;
    foreach (i; 0 .. 8)
        pc[i] = "0123456789abcdef"[(interrupted_pc >> (28 - 4 * i)) & 15];
    uart0_hw_puts("\r\nWatchdog: interrupted PC 0x");
    uart0_hw_puts(pc[]);
    uart0_hw_puts("\r\n");
}
