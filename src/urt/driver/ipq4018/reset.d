module urt.driver.ipq4018.reset;

import core.volatile : volatileStore;

nothrow @nogc:

enum bool reports_watchdog_cause = true;

auto chip_reset_cause()
{
    import urt.driver.qualcomm.watchdog : reset_by_watchdog;
    import urt.driver.reset : ResetCause;

    return reset_by_watchdog() ? ResetCause.watchdog : ResetCause.unknown;
}

noreturn chip_reset()
{
    import urt.driver.irq : irq_global_disable;

    irq_global_disable();
    // Dropping PS_HOLD removes the SoC's own power hold.
    volatileStore(cast(uint*)0x004a_b000, 0);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    for (;;)
        wait_for_reset();
}

private void wait_for_reset()
{
    asm nothrow @nogc { "wfi"; }
}
