module urt.driver.riscv.preempt_worker;

version (BL808_M0):

import core.volatile;

import urt.async : PreemptibleWorker, PreemptibleWorkerPort;
import urt.compiler : naked;
import urt.driver.timer : mtime_read, oneshot_set, timer_cancel, TimerRequest;
import urt.fibre : Fibre, yield;
import urt.time : Duration, usecs;

nothrow @nogc:

PreemptibleWorkerPort preemptible_worker_port()
    => PreemptibleWorkerPort(&resume, &disarm, null);

private:

extern(C) extern __gshared uint e907_worker_timer_target;

__gshared PreemptibleWorker* active_worker;
__gshared Fibre* active_fibre;
__gshared uint active_slice;
__gshared TimerRequest timer_request;
__gshared ubyte expired;
__gshared uint saved_stack_swap;

void resume(void*, ref PreemptibleWorker worker, ref Fibre fibre, Duration quantum, uint slice)
{
    assert(active_worker is null);
    active_worker = &worker;
    active_fibre = &fibre;
    active_slice = slice;
    // A parked interrupt frame must stay on the worker's stack. Boot2 leaves
    // mscratch pointing to a shared IRQ stack used when MEXSTATUS.SPSWAPEN is set.
    enum uint stack_swap = 1 << 17;
    uint status;
    asm nothrow @nogc { "csrrc %0, 0x7e1, %1" : "=r"(status) : "r"(stack_swap) : "memory"; }
    saved_stack_swap = status & stack_swap;
    volatileStore(&expired, ubyte(0));
    volatileStore(&e907_worker_timer_target, cast(uint)&e907_worker_timer_irq);
    arm(quantum);
    fibre.resume();
}

void disarm(void*)
{
    volatileStore(&e907_worker_timer_target, 0u);
    timer_cancel(timer_request);
    asm nothrow @nogc { "csrs 0x7e1, %0" :: "r"(saved_stack_swap) : "memory"; }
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
    volatileStore(&expired, ubyte(1));
}

extern(C) bool e907_worker_should_park(const void* frame, uint interrupted_level)
{
    if (!volatileLoad(&expired))
        return false;
    volatileStore(&expired, ubyte(0));

    if (interrupted_level == 0 && active_fibre.owns_stack_address(frame) &&
        active_worker.preempt_from_interrupt(active_slice))
        return true;

    // The compare can expire before the worker takes the stack.
    arm(10.usecs);
    return false;
}

extern(C) void e907_worker_yield()
{
    yield();
}

// The CLIC vector has already saved the caller's integer registers with th.ipush.
pragma(inline, false)
extern(C) void e907_worker_timer_irq() @naked
{
    asm nothrow @nogc
    {
        `
            mv      t0, sp
            andi    sp, sp, -16
            addi    sp, sp, -96
            sw      t0, 84(sp)
            csrr    t0, mstatus
            sw      t0, 88(sp)
            csrr    t0, mcause
            sw      t0, 92(sp)

            /* th.ipush preserves the integer caller-saved registers only. */
            fsw     ft0, 0(sp)
            fsw     ft1, 4(sp)
            fsw     ft2, 8(sp)
            fsw     ft3, 12(sp)
            fsw     ft4, 16(sp)
            fsw     ft5, 20(sp)
            fsw     ft6, 24(sp)
            fsw     ft7, 28(sp)
            fsw     fa0, 32(sp)
            fsw     fa1, 36(sp)
            fsw     fa2, 40(sp)
            fsw     fa3, 44(sp)
            fsw     fa4, 48(sp)
            fsw     fa5, 52(sp)
            fsw     fa6, 56(sp)
            fsw     fa7, 60(sp)
            fsw     ft8, 64(sp)
            fsw     ft9, 68(sp)
            fsw     ft10, 72(sp)
            fsw     ft11, 76(sp)
            frcsr   t0
            sw      t0, 80(sp)

            call    _irq_dispatch
            csrci   mstatus, 8
            lw      a0, 84(sp)
            lw      a1, 92(sp)
            srli    a1, a1, 16          /* mcause.MPIL */
            andi    a1, a1, 0xff
            call    e907_worker_should_park
            beqz    a0, .Lworker_restore

            /* Leave interrupt context before switching fibres. The original
             * mepc and mcause stay in the th.ipush frame for the final th.ipop. */
            lw      t0, 92(sp)
            csrw    mcause, t0
            lw      t0, 88(sp)
            csrw    mstatus, t0
            la      t0, .Lworker_park
            csrw    mepc, t0
            mret

        .Lworker_park:
            call    e907_worker_yield
            csrci   mstatus, 8

        .Lworker_restore:
            lw      t0, 80(sp)
            fscsr   t0
            flw     ft0, 0(sp)
            flw     ft1, 4(sp)
            flw     ft2, 8(sp)
            flw     ft3, 12(sp)
            flw     ft4, 16(sp)
            flw     ft5, 20(sp)
            flw     ft6, 24(sp)
            flw     ft7, 28(sp)
            flw     fa0, 32(sp)
            flw     fa1, 36(sp)
            flw     fa2, 40(sp)
            flw     fa3, 44(sp)
            flw     fa4, 48(sp)
            flw     fa5, 52(sp)
            flw     fa6, 56(sp)
            flw     fa7, 60(sp)
            flw     ft8, 64(sp)
            flw     ft9, 68(sp)
            flw     ft10, 72(sp)
            flw     ft11, 76(sp)

            lw      t0, 88(sp)
            csrw    mstatus, t0
            lw      sp, 84(sp)
            .word   0x0050000b          # th.ipop
        `
        :
        :
        : "memory";
    }
}

unittest
{
    import urt.async : WorkerPause;
    import urt.driver.timer : timer_wait;
    import urt.time : msecs;

    static struct Probe
    {
    nothrow @nogc:

        uint pauses;
        uint completions;
        uint checkpoints;
        ubyte release;

        static void run(void* ctx)
        {
            auto probe = cast(Probe*)ctx;
            immutable deadline = mtime_read() + cast(ulong)200.msecs.ticks;
            while (!volatileLoad(&probe.release) && mtime_read() < deadline)
                volatileStore(&probe.checkpoints, probe.checkpoints + 1);
        }

        static void paused(ref PreemptibleWorker, WorkerPause reason, void* ctx)
        {
            assert(reason == WorkerPause.timeslice);
            ++(cast(Probe*)ctx).pauses;
        }

        static void completed(ref PreemptibleWorker, void* ctx)
        {
            ++(cast(Probe*)ctx).completions;
        }
    }

    static __gshared ubyte peer_fired;

    static void peer_timer() nothrow @nogc
    {
        volatileStore(&peer_fired, ubyte(1));
    }

    static bool peer_ready() nothrow @nogc
        => volatileLoad(&peer_fired) != 0;

    PreemptibleWorker worker;
    assert(worker.init(preemptible_worker_port(), 8192));
    foreach (_; 0 .. 2)
    {
        Probe probe;
        assert(worker.start(&Probe.run, &probe, &Probe.paused, &Probe.completed));
        assert(worker.pending() && probe.pauses == 1 && probe.completions == 0);
        assert(worker.resume());
        assert(worker.pending() && probe.pauses == 2 && probe.checkpoints != 0);

        // The reactor must regain interrupt service while the worker is parked.
        TimerRequest peer;
        peer_fired = false;
        assert(oneshot_set(peer, mtime_read() + cast(ulong)1.msecs.ticks, &peer_timer));
        assert(timer_wait!peer_ready(mtime_read() + cast(ulong)20.msecs.ticks));
        volatileStore(&probe.release, ubyte(1));
        assert(worker.resume());
        assert(!worker.pending() && probe.completions == 1);
    }
    assert(worker.deinit());
}
