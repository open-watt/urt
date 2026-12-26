module urt.driver.ch32.reset;

version (CH32):

import urt.driver.ch32.irq : pfic_system_reset;
import urt.driver.ch32.watchdog : watchdog_reset_cause;

nothrow @nogc:


enum bool reports_watchdog_cause = true;

noreturn chip_reset()
{
    pfic_system_reset();
}

alias chip_reset_cause = watchdog_reset_cause;
