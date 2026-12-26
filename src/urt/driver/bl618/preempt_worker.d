module urt.driver.bl618.preempt_worker;

version (BareMetal):

import core.volatile;

import urt.async : PreemptibleWorker, PreemptibleWorkerPort;
import urt.compiler : naked;
import urt.driver.baremetal.exception : _irq_stack_top;
import urt.driver.bl618.irq : ClicFrame, clic_irq_tail, irq_disable;
import urt.driver.preempt_worker;
import urt.fibre : yield;

nothrow @nogc:

PreemptibleWorkerPort preemptible_worker_port()
    => slice_port(&expire);

private:

// The fibre's saved context at the stack base, and the trampoline, unpark, yield and co_swap frames below the park.
enum size_t park_reserve = 512;

void expire(void*)
{
    clic_irq_tail = &e907_worker_park;
}

extern(C) void e907_worker_park(ClicFrame* frame)
{
    clic_irq_tail = null;
    ClicFrame* interrupted;
    asm nothrow @nogc { "csrr %0, mscratch" : "=r"(interrupted); }
    ClicFrame* park = interrupted - 1;
    immutable parkable = active_fibre.owns_stack_address(interrupted) && active_fibre.owns_stack_address(cast(const(ubyte)*)park - park_reserve);
    if (!slice_preempt(parkable))
        return;
    *park = *frame;
    frame.mepc = cast(uint)&e907_worker_trampoline;
    asm nothrow @nogc { "csrw mscratch, %0" :: "r"(park) : "memory"; }
}

pragma(inline, false)
extern(C) void e907_worker_trampoline() @naked
{
    asm nothrow @nogc
    {
        `
        mv      a0, sp
        call    e907_worker_unpark
        mv      sp, a0
        tail    _clic_return
        `;
    }
}

extern(C) ClicFrame* e907_worker_unpark(ClicFrame* park)
{
    yield();
    irq_disable();
    ClicFrame* frame = cast(ClicFrame*)&_irq_stack_top - 1;
    *frame = *park;
    asm nothrow @nogc { "csrw mscratch, %0" :: "r"(park + 1) : "memory"; }
    active_worker.unparked();
    return frame;
}


unittest
{
    import urt.async : WorkerPause;
    import urt.driver.baremetal.exception : _stack_top;
    import urt.driver.timer : mtime_read, oneshot_set, periodic_set, timer_cancel, timer_wait, TimerRequest;
    import urt.fibre : AwakenEvent;
    import urt.time : msecs, usecs;
    import urt.util : Default, InPlace;

    {
        static final class Gate : AwakenEvent
        {
        nothrow @nogc:
            bool open;

            override bool ready()
                => open;
        }

        static struct Probe
        {
        nothrow @nogc:
            AwakenEvent gate;
            uint pauses;
            uint completions;
            uint spins;
            WorkerPause last;
            ubyte release;

            static void spin(void* ctx)
            {
                auto probe = cast(Probe*)ctx;
                immutable deadline = mtime_read() + cast(ulong)500.msecs.ticks;
                while (!volatileLoad(&probe.release) && mtime_read() < deadline)
                    volatileStore(&probe.spins, probe.spins + 1);
            }

            static void yields(void* ctx)
            {
                yield();
                yield((cast(Probe*)ctx).gate);
            }

            static void paused(ref PreemptibleWorker, WorkerPause reason, void* ctx)
            {
                auto probe = cast(Probe*)ctx;
                probe.last = reason;
                ++probe.pauses;
            }

            static void completed(ref PreemptibleWorker, void* ctx)
            {
                ++(cast(Probe*)ctx).completions;
            }
        }

        static __gshared uint load_ticks, load_off_irq_stack;
        static __gshared ubyte peer_fired;

        static void check_irq_stack() nothrow @nogc
        {
            uint local;
            if (cast(void*)&local < &_stack_top || cast(void*)&local >= &_irq_stack_top)
                ++load_off_irq_stack;
        }

        static void load(void*) nothrow @nogc
        {
            ++load_ticks;
            check_irq_stack();
        }

        static void peer(void*) nothrow @nogc
        {
            check_irq_stack();
            volatileStore(&peer_fired, ubyte(1));
        }

        static bool peer_ready() nothrow @nogc
            => volatileLoad(&peer_fired) != 0;

        PreemptibleWorker worker;
        assert(worker.init(preemptible_worker_port(), 4096));

        TimerRequest load_timer;
        assert(periodic_set(load_timer, 50.usecs, &load));
        foreach (_; 0 .. 2)
        {
            Probe probe;
            assert(worker.start(&Probe.spin, &probe, &Probe.paused, &Probe.completed));
            assert(worker.pending() && probe.pauses == 1 && probe.last == WorkerPause.timeslice);
            assert(worker.resume());
            assert(worker.pending() && probe.pauses == 2 && probe.spins != 0);

            // The reactor keeps its IRQs, on the IRQ stack, while the worker is parked.
            TimerRequest shot;
            peer_fired = 0;
            assert(oneshot_set(shot, mtime_read() + cast(ulong)1.msecs.ticks, &peer));
            assert(timer_wait!peer_ready(mtime_read() + cast(ulong)20.msecs.ticks));

            // Quanta short enough to expire inside the resume path must not stack a second park.
            foreach (i; 0 .. 2000)
                assert(worker.resume(5.usecs));
            assert(worker.pending() && probe.pauses > 1000);

            volatileStore(&probe.release, ubyte(1));
            assert(worker.resume());
            assert(!worker.pending() && probe.completions == 1);
        }
        timer_cancel(load_timer);
        assert(load_ticks > 100, "the IRQ load did not run");
        assert(load_off_irq_stack == 0, "an IRQ ran off the IRQ stack");

        {
            auto gate = InPlace!Gate(Default);
            Probe probe;
            probe.gate = gate;
            assert(worker.start(&Probe.yields, &probe, &Probe.paused, &Probe.completed));
            assert(worker.pending() && probe.pauses == 1 && probe.last == WorkerPause.voluntary);
            assert(worker.resume());
            assert(worker.pending() && probe.pauses == 2 && probe.last == WorkerPause.waiting);
            assert(!worker.resume());
            gate.open = true;
            assert(worker.resume());
            assert(!worker.pending() && probe.completions == 1);
        }

        {
            // A worker parked on a timeslice must not keep another from being preempted.
            PreemptibleWorker other;
            assert(other.init(preemptible_worker_port(), 4096));
            Probe a, b;
            assert(worker.start(&Probe.spin, &a, &Probe.paused, &Probe.completed));
            assert(worker.pending() && a.pauses == 1 && a.last == WorkerPause.timeslice);
            assert(other.start(&Probe.spin, &b, &Probe.paused, &Probe.completed));
            foreach (i; 0 .. 200)
                assert(other.resume(5.usecs));
            assert(other.pending() && b.pauses > 100 && b.last == WorkerPause.timeslice);
            assert(worker.pending() && a.pauses == 1);
            foreach (i; 0 .. 200)
            {
                assert(worker.resume(5.usecs));
                assert(other.resume(5.usecs));
            }
            assert(worker.pending() && other.pending() && a.pauses > 100 && b.pauses > 200);
            volatileStore(&a.release, ubyte(1));
            volatileStore(&b.release, ubyte(1));
            while (worker.pending())
                assert(worker.resume());
            while (other.pending())
                assert(other.resume());
            assert(a.completions == 1 && b.completions == 1);
            assert(other.deinit());
        }
        assert(worker.deinit());
    }

    {
        static struct Sum
        {
        nothrow @nogc:
            uint iterations;
            uint pauses;
            float sum;
            float tail;

            static void run(void* ctx)
            {
                asm nothrow @nogc { "fsrmi 0" ::: "memory"; }
                auto acc = cast(Sum*)ctx;
                float s = 0, x = 1.0f, y = 0.5f, z = 3.0f;
                foreach (_; 0 .. volatileLoad(&acc.iterations))
                {
                    s += x * y;
                    x += 0.25f;
                    y = y * 0.999f + 0.001f;
                    z = z * 1.0001f - s * 1e-9f;
                }
                acc.sum = s;
                acc.tail = z;
            }

            static void paused(ref PreemptibleWorker, WorkerPause, void* ctx)
            {
                ++(cast(Sum*)ctx).pauses;
            }
        }

        pragma(inline, false)
        static float churn(uint base) nothrow @nogc
        {
            float[16] v;
            foreach (k, ref e; v)
                e = (k + base) * 1.37f;
            foreach (_; 0 .. 64)
                foreach (k; 0 .. 16)
                    v[k] = v[k] * 0.999f + v[(k + 1) & 15] * 0.333f + 0.1f;
            float t = 0;
            foreach (e; v)
                t += e;
            return t;
        }

        static __gshared uint seed = 7;
        Sum reference;
        reference.iterations = 1_000_000;
        Sum.run(&reference);
        asm nothrow @nogc { "fsrmi 1" ::: "memory"; }
        immutable float rtz = churn(volatileLoad(&seed));
        asm nothrow @nogc { "fsrmi 0" ::: "memory"; }
        assert(rtz != churn(volatileLoad(&seed)), "the rounding mode does not reach the foreground's result");

        // co_swap does not carry fcsr, so the foreground sets round-toward-zero before every check; a park must restore the worker's.
        PreemptibleWorker worker;
        assert(worker.init(preemptible_worker_port(), 4096));
        Sum acc;
        acc.iterations = reference.iterations;
        uint fg_bad;
        assert(worker.start(&Sum.run, &acc, &Sum.paused, null));
        while (worker.pending())
        {
            asm nothrow @nogc { "fsrmi 1" ::: "memory"; }
            if (churn(volatileLoad(&seed)) != rtz)
                ++fg_bad;
            assert(worker.resume());
        }
        asm nothrow @nogc { "fsrmi 0" ::: "memory"; }
        assert(worker.deinit());
        assert(acc.pauses > 2, "the float worker was not preempted");
        assert(acc.sum == reference.sum && acc.tail == reference.tail, "float state corrupted across parks");
        assert(fg_bad == 0, "foreground float state corrupted across slices");
    }
}
