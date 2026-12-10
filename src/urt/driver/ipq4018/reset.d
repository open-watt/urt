module urt.driver.ipq4018.reset;

import core.volatile : volatileStore;

public import urt.driver.qualcomm.watchdog : chip_reset_cause, reports_watchdog_cause;

nothrow @nogc:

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

void persist_writeback(const(void)* p, size_t n)
{
    for (size_t a = cast(size_t)p & ~size_t(31); a < cast(size_t)p + n; a += 32)
        asm nothrow @nogc { "mcr p15, 0, %0, c7, c10, 1" : : "r"(a) : "memory"; }
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

private void wait_for_reset()
{
    asm nothrow @nogc { "wfi"; }
}
