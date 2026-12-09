module urt.driver.preempt_worker;

version (Beken)
    version = SlicedWorker;
else version (CortexMPreemptibleWorker)
    version = SlicedWorker;
else version (BL618)
    version = SlicedWorker;
else version (BL808_M0)
    version = SlicedWorker;
version (SlicedWorker):

import urt.async : PreemptibleWorker, PreemptibleWorkerPort;
import urt.driver.timer : mtime_read, oneshot_set, timer_cancel, TimerRequest;
import urt.fibre : Fibre;
import urt.time : Duration, usecs;

nothrow @nogc:

package(urt.driver):

alias SliceExpire = void function() nothrow @nogc;

__gshared PreemptibleWorker* active_worker;
__gshared Fibre* active_fibre;
__gshared uint active_slice;

// expire runs in the timer IRQ that ends a slice.
PreemptibleWorkerPort slice_port(SliceExpire expire)
{
    slice_expire = expire;
    return PreemptibleWorkerPort(&slice_resume, &slice_disarm, null);
}

void slice_disarm(void*)
{
    timer_cancel(slice_timer);
    active_worker = null;
}

void slice_arm(Duration delay)
{
    immutable now = mtime_read();
    immutable ticks = cast(ulong)delay.ticks;
    oneshot_set(slice_timer, ticks >= ulong.max - now ? ulong.max - 1 : now + ticks, slice_expire);
}

// The deadline can pass before the worker takes its stack, or while it unparks.
bool slice_preempt(bool parkable)
{
    if (parkable && active_worker.preempt_from_interrupt(active_slice))
        return true;
    slice_arm(10.usecs);
    return false;
}

private:
__gshared TimerRequest slice_timer;
__gshared SliceExpire slice_expire;

void slice_resume(void*, ref PreemptibleWorker worker, ref Fibre fibre, Duration quantum, uint slice)
{
    assert(active_worker is null);
    active_worker = &worker;
    active_fibre = &fibre;
    active_slice = slice;
    slice_arm(quantum);
    fibre.resume();
}
