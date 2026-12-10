module urt.driver.ipq4018.system;

import urt.driver.irq : irq_init, irq_global_enable;
import urt.driver.ipq4018.fault : assert_reset;
import urt.driver.qualcomm.timer : timer_init;
import urt.driver.qualcomm.watchdog : wdt_latch_reset, wdt_stop;
import urt.exception : assert_handler;

nothrow @nogc:

extern(C) void ipq4018_init()
{
    wdt_latch_reset();
    wdt_stop();
    assert_handler = &assert_reset;
    irq_init();
    timer_init();
    irq_global_enable();
}

extern(C) noreturn _exit(int)
{
    import urt.driver.ipq4018.reset : chip_reset;

    chip_reset();
}
