module urt.driver.ipq4018.fault;

import urt.driver.ipq4018.reset : chip_reset;
import urt.driver.qualcomm.watchdog : wdt_start;
import urt.driver.reset : reset_record_crash;

nothrow @nogc:

extern(C) noreturn ipq4018_fault()
{
    asm nothrow @nogc { "cpsid aif" ::: "memory"; }
    // A second fault must not postpone the watchdog by rearming it.
    if (_faulting)
        for (;;) {}
    _faulting = true;
    wdt_start(250);
    reset_record_crash();
    chip_reset();
}

void assert_reset(string, size_t, string)
{
    ipq4018_fault();
}

private __gshared bool _faulting;
