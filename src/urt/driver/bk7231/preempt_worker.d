module urt.driver.bk7231.preempt_worker;

version (Beken):
version (BareMetal):

import core.volatile;

import urt.async : PreemptibleWorkerPort;
import urt.driver.arm.fibre_irq : arm_worker_irq_tail;
import urt.driver.preempt_worker;

nothrow @nogc:

PreemptibleWorkerPort preemptible_worker_port()
{
    auto port = slice_port(&expire);
    port.disarm = &disarm;
    return port;
}

extern(C) bool arm_worker_should_park(const void* interrupted_sp)
{
    volatileStore(&arm_worker_irq_target, 0u);
    return slice_preempt(active_fibre.owns_stack_address(interrupted_sp));
}

private:

extern(C) extern __gshared uint arm_worker_irq_target;

void disarm(void* context)
{
    slice_disarm(context);
    volatileStore(&arm_worker_irq_target, 0u);
}

void expire(void*)
{
    // IRQ exit confirms the interrupted SVC stack belongs to this worker.
    volatileStore(&arm_worker_irq_target, cast(uint)&arm_worker_irq_tail);
}
