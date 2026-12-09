module urt.driver.cortex_m.preempt_worker;

version (CortexMPreemptibleWorker):

import urt.async : PreemptibleWorkerPort;
import urt.driver.cortex_m.fibre_irq : can_park_worker, enable_worker_switch, pend_worker_switch;
import urt.driver.preempt_worker;

nothrow @nogc:

// CORTEX_M_PREEMPTIBLE_WORKER=1 reserves PendSV on bare metal.
PreemptibleWorkerPort preemptible_worker_port()
{
    enable_worker_switch();
    return slice_port(&expire);
}

private:

void expire(void*)
{
    if (slice_preempt(can_park_worker(*active_fibre)))
        pend_worker_switch();
}
