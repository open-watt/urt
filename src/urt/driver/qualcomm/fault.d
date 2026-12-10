module urt.driver.qualcomm.fault;

import urt.driver.irq : irq_global_disable;
import urt.driver.qualcomm.watchdog : wdt_latch_reset, wdt_start, wdt_stop;
import urt.driver.reset : ResetMark, reset_record_crash, reset_record_mark, system_reset;

nothrow @nogc:

extern(C) void qualcomm_fault_init()
{
    import urt.exception : assert_handler;

    wdt_latch_reset();
    wdt_stop();
    assert_handler = &assert_reset;
}

extern(C) noreturn qualcomm_fault()
{
    irq_global_disable();
    // A second fault must not postpone the watchdog by rearming it.
    if (_faulting)
        for (;;) {}
    _faulting = true;
    wdt_start(250);
    reset_record_crash();
    system_reset();
}

void assert_reset(string, size_t, string)
{
    qualcomm_fault();
}

extern(C) noreturn _exit(int status)
{
    if (status != 0)
        qualcomm_fault();
    reset_record_mark(ResetMark.deliberate);
    system_reset();
}

private __gshared bool _faulting;
