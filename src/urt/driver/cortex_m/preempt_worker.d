module urt.driver.cortex_m.preempt_worker;

version (CortexMPreemptibleWorker):

import urt.async : PreemptibleWorker, PreemptibleWorkerPort;
import urt.driver.cortex_m.fibre_irq : can_park_worker, enable_worker_switch, pend_worker_switch;
import urt.driver.timer : mtime_read, oneshot_set, timer_cancel, TimerRequest;
import urt.fibre : Fibre;
import urt.time : Duration, usecs;

nothrow @nogc:

// CORTEX_M_PREEMPTIBLE_WORKER=1 reserves PendSV on bare metal.
PreemptibleWorkerPort preemptible_worker_port()
{
    enable_worker_switch();
    return PreemptibleWorkerPort(&resume, &disarm, null);
}

private:
__gshared PreemptibleWorker* active_worker;
__gshared Fibre* active_fibre;
__gshared uint active_slice;
__gshared TimerRequest timer_request;

void resume(void*, ref PreemptibleWorker worker, ref Fibre fibre, Duration quantum, uint slice)
{
    assert(active_worker is null);
    active_worker = &worker;
    active_fibre = &fibre;
    active_slice = slice;
    arm(quantum);
    fibre.resume();
}

void disarm(void*)
{
    timer_cancel(timer_request);
    active_worker = null;
}

void arm(Duration delay)
{
    immutable now = mtime_read();
    immutable ticks = cast(ulong)delay.ticks;
    oneshot_set(timer_request, ticks >= ulong.max - now ? ulong.max - 1 : now + ticks, &expire);
}

void expire()
{
    if (active_worker is null)
        return;
    if (!can_park_worker(*active_fibre))
    {
        arm(10.usecs);
        return;
    }
    if (active_worker.preempt_from_interrupt(active_slice))
        pend_worker_switch();
}
