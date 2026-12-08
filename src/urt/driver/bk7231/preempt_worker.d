module urt.driver.bk7231.preempt_worker;

version (Beken):

import core.volatile;

import urt.async : PreemptibleWorker, PreemptibleWorkerPort;
import urt.driver.arm.fibre_irq : arm_worker_irq_tail;
import urt.driver.timer : mtime_read, oneshot_set, timer_cancel, TimerRequest;
import urt.fibre : Fibre;
import urt.time : Duration, usecs;

nothrow @nogc:

PreemptibleWorkerPort preemptible_worker_port()
    => PreemptibleWorkerPort(&resume, &disarm, null);

extern(C) bool arm_worker_should_park(const void* interrupted_sp)
{
    volatileStore(&arm_worker_irq_target, 0u);
    if (active_worker is null)
        return false;
    if (active_fibre.owns_stack_address(interrupted_sp) &&
        active_worker.preempt_from_interrupt(active_slice))
        return true;

    // The deadline may have fired before the fibre switched stacks.
    arm(10.usecs);
    return false;
}

private:

extern(C) extern __gshared uint arm_worker_irq_target;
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
    volatileStore(&arm_worker_irq_target, 0u);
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

    // IRQ exit confirms the interrupted SVC stack belongs to this worker.
    volatileStore(&arm_worker_irq_target, cast(uint)&arm_worker_irq_tail);
}
