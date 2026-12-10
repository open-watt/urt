module urt.driver.ipq4018.system;

import urt.driver.irq : irq_init, irq_global_enable;
import urt.driver.qualcomm.fault : qualcomm_fault_init;
import urt.driver.qualcomm.timer : timer_init;

nothrow @nogc:

extern(C) void ipq4018_init()
{
    qualcomm_fault_init();
    irq_init();
    timer_init();
    irq_global_enable();
}
