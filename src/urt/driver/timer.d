// Unified timer driver
//
// A backend with a hardware compare (has_timer_compare) exports timer_compare_arm(deadline), which raises the
// timer interrupt once mtime reaches the deadline, at once if it already has, and disarms on ulong.max. Its
// interrupt calls timer_compare_fired(). This module schedules periodic ticks, one-shots and wakes on that compare.
// Software backends dispatch the same schedule from a timer task or thread.
module urt.driver.timer;

import urt.attribute : critical, isr_safe;
import urt.driver.irq : has_wait_for_interrupt, irq_critical, irq_global_enable, irq_global_set, irq_wait;
import urt.driver.timer_queue : TimerQueue, next_periodic_deadline;
import urt.time : Duration, dur, get_time;

version (Espressif)
    version = SoftwareOneShots;
else version (Windows)
    version = SoftwareOneShots;
else version (linux)
    version = SoftwareOneShots;

version (SoftwareOneShots)
    import urt.driver.soft_timer : soft_timer_init, soft_timer_ready, soft_timer_lock, soft_timer_rearm;

version (BL808_M0)
    public import urt.driver.bl618.timer;
else version (BL808)
    public import urt.driver.bl808_d0.timer;
else version (BL618)
    public import urt.driver.bl618.timer;
else version (Beken)
    public import urt.driver.bk7231.timer;
else version (AmebaD)
    public import urt.driver.ameba.timer;
else version (BK7258)
    public import urt.driver.bk7258.timer;
else version (RP2)
    public import urt.driver.rp2.timer;
else version (CH32)
    public import urt.driver.ch32.timer;
else version (MT7621)
    public import urt.driver.mt7621.timer;
else version (Qualcomm)
    public import urt.driver.qualcomm.timer;
else version (STM32)
    public import urt.driver.stm32.timer;
else version (Espressif)
    public import urt.driver.esp32.timer;
else
{
    enum uint mtime_freq_hz = 0;
    enum bool has_mtime = false;
    enum bool has_rtc = false;
    enum bool has_mcycle = false;
    enum bool has_timer_compare = false;
}

nothrow @nogc:


alias TimerCallback = void function(void* context) nothrow @nogc;

struct TimerRequest
{
    @disable this(ref TimerRequest);
    @disable this(TimerRequest);

package(urt.driver):
    TimerRequest* next;
    TimerCallback callback;
    void* context;
    ulong deadline;
    ulong period;
}

version (SoftwareOneShots)
    enum bool has_oneshot_timer = true;
else
    enum bool has_oneshot_timer = has_timer_compare;
enum bool has_periodic_timer = has_oneshot_timer;

// ====================================================================
// Driver API
// ====================================================================

// Waiting

// Poll done() once per pass until it holds (true) or mtime reaches deadline (false). done() runs with interrupts
// masked. A pass halts where the platform can wake on the deadline and it is further off than spin_margin, and
// spins otherwise. ulong.max waits without a deadline.
static if (has_mtime)
{
    bool timer_wait(alias done)(ulong deadline)
    {
        static if (has_timer_compare && has_wait_for_interrupt)
        {
            // The timer IRQ cannot be relied on to wake a wait in its own callback.
            immutable margin = _dispatching ? ulong.max : spin_margin;
            return wait_until!(done, mtime_read, timer_wake_at, irq_wait, irq_critical)(deadline, margin);
        }
        else
            return wait_until!(done, mtime_read, (ulong) {}, () {}, no_guard)(deadline, ulong.max);
    }

    enum ulong spin_margin = mtime_freq_hz / 50_000;
}

// Timer requests

static if (has_oneshot_timer)
{
    // The deadline uses get_time().ticks. On compare targets the callback
    // runs in IRQ context; the software backend requires task/thread context.
    // Keep the request at a stable address until it fires or is cancelled.
    // Equal deadlines fire in submission order. A callback may reuse its request.
    // False means the platform could not initialize its timer service.
    bool oneshot_set(ref TimerRequest request, ulong deadline, TimerCallback cb, void* context = null)
        => arm_request(request, deadline, cb, context, 0);

    // A late callback keeps its original phase and skips missed intervals.
    // The next occurrence is queued before the callback runs.
    bool periodic_set(ref TimerRequest request, Duration interval, TimerCallback cb, void* context = null)
    {
        if (interval <= Duration.zero || !cb)
        {
            timer_cancel(request);
            return true;
        }
        immutable now = get_time().ticks;
        immutable period = cast(ulong)interval.ticks;
        return period < ulong.max - now && arm_request(request, now + period, cb, context, period);
    }

    // Removes a pending deadline. A callback already dispatched still runs.
    bool timer_cancel(ref TimerRequest request)
    {
        if (!schedule_ready())
            return false;
        auto guard = schedule_lock();
        return cancel_locked(request);
    }
}

// A one-shot an interrupt may arm; arming it again moves its deadline, and arming a closed one does nothing.
// The callback runs in the timer interrupt, or in the esp_timer task on Espressif.
version (Espressif)
    enum bool has_isr_oneshot = true;
else
    enum bool has_isr_oneshot = has_timer_compare;

static if (has_isr_oneshot)
{
    struct IsrOneShot
    {
    private:
        version (Espressif)
            void* _timer;
        else
        {
            TimerRequest _request;
            TimerCallback _callback;
        }
    }

    bool isr_oneshot_open(ref IsrOneShot shot, TimerCallback callback, void* context)
    {
        version (Espressif)
        {
            shot._timer = urt_isr_oneshot_create(callback, context);
            return shot._timer !is null;
        }
        else
        {
            auto guard = schedule_lock();
            shot._callback = callback;
            shot._request.context = context;
            return true;
        }
    }

    @isr_safe @isr_oneshot_placement void isr_oneshot_arm(ref IsrOneShot shot, Duration delay)
    {
        version (Espressif)
        {
            static assert(mtime_freq_hz == 1_000_000);
            urt_isr_oneshot_arm(&shot._timer, delay.ticks);
        }
        else
        {
            auto guard = schedule_lock();
            if (shot._callback)
                arm_locked(shot._request, mtime_read() + delay.ticks, shot._callback, shot._request.context, 0);
        }
    }

    // A callback already dispatched still runs, except on Espressif, where close waits for it unless called from it.
    void isr_oneshot_close(ref IsrOneShot shot)
    {
        version (Espressif)
            urt_isr_oneshot_delete(&shot._timer);
        else
        {
            auto guard = schedule_lock();
            shot._callback = null;
            cancel_locked(shot._request);
        }
    }
}

static if (has_timer_compare)
{
    // Take a timer interrupt once mtime reaches deadline. An earlier wake already armed stands, so a waiter
    // may wake early and must re-arm.
    void timer_wake_at(ulong deadline)
    {
        auto guard = irq_critical();
        if (deadline < _schedule.wake)
        {
            _schedule.wake = deadline;
            if (!_dispatching)
                rearm();
        }
    }

    void timer_compare_fired()
        => dispatch_timer();
}

static if (has_oneshot_timer)
{
    private void dispatch_timer()
    {
        foreach (i; 0 .. dispatch_batch_limit)
        {
            TimerCallback callback;
            void* context;
            {
                auto guard = schedule_lock();
                if (i == 0)
                {
                    if (_dispatching)
                        return;
                    _dispatching = true;
                }
                callback = _schedule.fire(get_time().ticks, context);
                if (!callback)
                {
                    _dispatching = false;
                    rearm();
                    return;
                }
            }
            callback(context);
        }
        auto guard = schedule_lock();
        _dispatching = false;
        // A due head after hitting the limit gets another dispatch.
        rearm();
    }
}

// The epoch the RTC counter is measured from, in retained memory beside the counter itself.
static if (has_rtc)
{
    version (Bouffalo)
    {
        alias RtcPersist = HbnPersist;
        RtcPersist* persistent_state() => hbn_persist();
    }
    else
    {
        struct RtcPersist
        {
            enum uint magic_value = 0x4F57_4254; // "OWBT" (OpenWatt Boot Time)

            uint magic;
            long utc_offset; // RTC ticks from the counter's epoch to the Unix epoch
        }

        import urt.attribute : persist, used;
        @persist @used __gshared RtcPersist _rtc_persist;

        RtcPersist* persistent_state() => &_rtc_persist;
    }
}


unittest
{
    static assert(mtime_freq_hz > 0 || !has_mtime, "has_mtime requires a known mtime frequency");
    static assert(!has_mcycle || has_mtime, "mcycle without mtime makes no sense in this codebase");
    static assert(!has_timer_compare || has_mtime, "a compare needs an mtime to compare against");

    static if (has_mtime)
    {{
        ulong start = mtime_read();
        assert(mtime_read() >= start, "mtime went backwards");
        ulong observed = start;
        foreach (_; 0 .. 1_000_000)
        {
            observed = mtime_read();
            if (observed > start)
                break;
        }
        assert(observed > start, "mtime did not advance within 1M reads");
    }}

    static if (has_mcycle)
    {{
        ulong start = mcycle_read();
        ulong observed = start;
        foreach (_; 0 .. 10_000)
        {
            observed = mcycle_read();
            if (observed > start)
                break;
        }
        assert(observed > start, "cycle counter is stuck");
    }}

    static if (has_rtc)
    {{
        rtc_enable();
        ulong r = rtc_read();
        assert(rtc_read() >= r, "the RTC went backwards");
    }}

    {
        static void a(void*) {}
        static void b(void*) {}
        static void c(void*) {}
        Schedule s;
        void* context;
        TimerRequest fast, slow;
        s.set(fast, 10, &a, &fast, 10);
        s.set(slow, 15, &b, null, 15);
        assert(s.fire(35, context) is &a && context is &fast, "the oldest due request did not fire first");
        assert(s.fire(35, context) is &b && s.deadline() == 40, "late periodic requests lost their phases");
        assert(s.fire(40, context) is &a && context is &fast && s.deadline() == 45, "a periodic request lost its context");
        assert(s.fire(44, context) is null);
        assert(s.fire(45, context) is &b && s.deadline() == 50);
        assert(s.cancel(fast) && s.deadline() == 60);
        assert(s.cancel(slow) && s.deadline() == ulong.max);

        s = Schedule();
        TimerRequest first, second, third;
        s.set(first, 100, &b);
        s.wake = 200;
        assert(s.deadline() == 100);
        assert(s.fire(100, context) is &b && s.requests.front() is null && s.wake == 200, "a wait disturbed the pending one-shot");
        assert(s.deadline() == 200);
        assert(s.fire(200, context) is null && s.wake == ulong.max && s.deadline() == ulong.max);

        s = Schedule();
        s.wake = 50;
        s.set(first, 100, &b);
        assert(s.fire(50, context) is null && s.deadline() == 100, "a wake consumed the one-shot");

        s.set(second, 30, &a);
        s.set(third, 30, &c);
        assert(s.deadline() == 30, "an earlier one-shot did not replace the compare deadline");
        assert(s.fire(30, context) is &a && s.deadline() == 30, "equal deadlines lost FIFO order");
        assert(!s.cancel(second), "a dispatched request was cancelled");
        assert(s.fire(30, context) is &c && s.deadline() == 100, "dispatch disturbed another request");

        s.set(second, 60, &a);
        s.set(first, 40, &b);
        assert(s.deadline() == 40, "a pending request did not move to its new deadline");
        assert(s.cancel(first) && s.deadline() == 60, "cancelling the head did not reveal the next request");
        assert(s.fire(100, context) is &a && s.deadline() == ulong.max, "a cancelled request was still queued");
    }

    {
        __gshared Schedule s;
        __gshared ulong clock;
        static ulong now() => clock;
        static void wake_at(ulong deadline)
        {
            if (deadline < s.wake)
                s.wake = deadline;
        }
        static void wait()
        {
            immutable deadline = s.deadline();
            assert(deadline != ulong.max, "halted with no wake armed");
            clock = deadline;
            void* context;
            s.fire(clock, context);
        }

        __gshared uint polls;
        static bool never() { ++polls; return false; }
        static bool third() => ++polls == 3;

        s = Schedule();
        s.wake = 50;
        clock = 0;
        assert(!wait_until!(never, now, wake_at, wait, no_guard)(100, 0) && clock == 100, "an earlier wake cut the wait short");

        static void step() { ++clock; }
        clock = polls = 0;
        assert(wait_until!(third, now, wake_at, step, no_guard)(100, 0) && polls == 3 && clock == 2, "done was polled past its success");

        // DMD's 32-bit PIC codegen clobbers the address it increments through in `return clock++`.
        static ulong ticking()
        {
            immutable t = clock;
            ++clock;
            return t;
        }
        static void no_halt() { assert(false, "halted within the spin margin"); }
        clock = 0;
        assert(!wait_until!(never, ticking, wake_at, no_halt, no_guard)(10, 20) && clock == 11);
    }

    static if (has_timer_compare)
    {
        import core.volatile : volatileLoad;

        __gshared uint ticks, shots;
        static void on_tick(void*) { ++ticks; }
        static void on_shot(void*) { ++shots; }
        enum ulong ms = mtime_freq_hz / 1000;
        static void wait(ulong duration)
        {
            immutable start = mtime_read();
            while (mtime_read() - start < duration)
            {}
        }

        TimerRequest request, periodic;
        immutable was_global = irq_global_enable();
        scope (exit)
        {
            timer_cancel(request);
            timer_cancel(periodic);
            irq_global_set(was_global);
        }

        {
            // A trap that writes outside its saved frame clobbers the interrupted one.
            ubyte[256] canary;
            foreach (i, ref b; canary)
                b = cast(ubyte)((i * 0x9Eu) ^ 0xA5u);

            ticks = 0;
            periodic_set(periodic, dur!"usecs"(200), &on_tick);
            wait(2 * ms);
            timer_cancel(periodic);
            immutable fired = volatileLoad(&ticks);
            assert(fired >= 5, "the periodic tick fired too few times");
            foreach (i, b; canary)
                assert(b == cast(ubyte)((i * 0x9Eu) ^ 0xA5u), "stack clobbered across the timer interrupt");

            wait(ms);
            assert(volatileLoad(&ticks) == fired, "the periodic tick fired after cancellation");
        }

        static if (has_wait_for_interrupt)
        {{
            // The wait loop's check and halt are atomic only if a halt with interrupts masked ends on a pending one.
            auto guard = irq_critical();
            immutable start = mtime_read();
            timer_wake_at(start + ms);
            irq_wait();
            assert(mtime_read() - start < 20 * ms, "a masked halt did not end on the pending wake");
        }}

        {
            shots = 0;
            oneshot_set(request, mtime_read() + ms, &on_shot);
            wait(5 * ms);
            assert(volatileLoad(&shots) == 1, "the one-shot did not fire exactly once");

            oneshot_set(request, mtime_read() - ms, &on_shot);
            wait(ms);
            assert(volatileLoad(&shots) == 2, "a one-shot deadline already passed did not fire");

            oneshot_set(request, mtime_read() + ms, &on_shot);
            timer_cancel(request);
            wait(2 * ms);
            assert(volatileLoad(&shots) == 2, "a cancelled one-shot fired");

            oneshot_set(request, mtime_read() + 2 * ms, &on_shot);
            timer_wake_at(mtime_read() + ms);
            timer_wake_at(mtime_read() + 3 * ms);
            wait(4 * ms);
            assert(volatileLoad(&shots) == 3, "a wake displaced the pending one-shot");
        }

        {
            ticks = shots = 0;
            periodic_set(periodic, dur!"usecs"(500), &on_tick);
            oneshot_set(request, mtime_read() + 2 * ms, &on_shot);
            wait(5 * ms);
            timer_cancel(periodic);
            assert(volatileLoad(&shots) == 1, "the one-shot was lost under a running periodic tick");
            assert(volatileLoad(&ticks) >= 5, "the one-shot disturbed the periodic tick");
        }

        {
            static bool never_ready()
                => false;

            static void wait_twice(void*)
            {
                foreach (_; 0 .. 2)
                    timer_wait!never_ready(mtime_read() + mtime_freq_hz / 5_000);
                on_shot(null);
            }

            TimerRequest head;
            TimerRequest[dispatch_batch_limit + 2] burst;
            shots = 0;
            {
                auto guard = irq_critical();
                immutable deadline = mtime_read();
                oneshot_set(head, deadline, &wait_twice);
                foreach (ref item; burst)
                    oneshot_set(item, deadline, &on_shot);
            }
            wait(5 * ms);
            assert(volatileLoad(&shots) == burst.length + 1, "the timer IRQ left due callbacks unserviced");
        }

        {
            __gshared uint isr_shots;
            __gshared IsrOneShot shot;
            static void on_isr_shot(void* context) { ++*cast(uint*)context; }
            static void arm_from_isr(void*) { isr_oneshot_arm(shot, dur!"msecs"(1)); }

            assert(isr_oneshot_open(shot, &on_isr_shot, &isr_shots));
            isr_oneshot_arm(shot, dur!"msecs"(1));
            wait(3 * ms);
            assert(volatileLoad(&isr_shots) == 1, "an armed IsrOneShot did not fire exactly once");

            isr_oneshot_arm(shot, dur!"msecs"(4));
            wait(2 * ms);
            isr_oneshot_arm(shot, dur!"msecs"(4));
            wait(3 * ms);
            assert(volatileLoad(&isr_shots) == 1, "arming again did not move the deadline");
            wait(3 * ms);
            assert(volatileLoad(&isr_shots) == 2, "the moved deadline did not fire");

            oneshot_set(request, mtime_read() + ms, &arm_from_isr);
            wait(4 * ms);
            assert(volatileLoad(&isr_shots) == 3, "an IsrOneShot armed from the timer interrupt did not fire");

            isr_oneshot_arm(shot, dur!"msecs"(1));
            isr_oneshot_close(shot);
            wait(3 * ms);
            assert(volatileLoad(&isr_shots) == 3, "a closed IsrOneShot fired");

            oneshot_set(request, mtime_read() + ms, &arm_from_isr);
            wait(4 * ms);
            assert(volatileLoad(&isr_shots) == 3, "an interrupt arming a closed IsrOneShot queued it");
        }
    }

    version (SoftwareOneShots)
    {
        import urt.atomic : atomicLoad, atomicStore;
        import urt.system : sleep;
        import urt.time : msecs;

        static shared uint order;
        static shared uint fast_ticks, slow_ticks;
        static shared uint fast_seen, slow_seen;
        static void first(void*) { atomicStore(order, (atomicLoad(order) << 4) | 1u); }
        static void second(void*) { atomicStore(order, (atomicLoad(order) << 4) | 2u); }
        static void cancelled(void*) { atomicStore(order, (atomicLoad(order) << 4) | 3u); }
        static void tick_fast(void*) { atomicStore(fast_ticks, atomicLoad(fast_ticks) + 1); }
        static void tick_slow(void*) { atomicStore(slow_ticks, atomicLoad(slow_ticks) + 1); }

        static void sample_ticks(void* context)
        {
            atomicStore(fast_seen, atomicLoad(fast_ticks));
            atomicStore(slow_seen, atomicLoad(slow_ticks));
            second(context);
        }

        // Bounded by passes, not time, so a stall of the whole machine is not held against the timer.
        static bool wait_for(ref shared uint value, uint expected)
        {
            foreach (_; 0 .. 2000)
            {
                if (atomicLoad(value) == expected)
                    return true;
                sleep(1.msecs);
            }
            return false;
        }

        TimerRequest early, late, removed, fast, slow;
        scope (exit)
        {
            timer_cancel(early);
            timer_cancel(late);
            timer_cancel(removed);
            timer_cancel(fast);
            timer_cancel(slow);
        }
        assert(periodic_set(fast, 5.msecs, &tick_fast));
        assert(periodic_set(slow, 7.msecs, &tick_slow));
        {
            // Preemption between these must not let the worker reach one before the next is armed or cancelled.
            auto guard = schedule_lock();
            immutable now = get_time();
            arm_locked(late, (now + 60.msecs).ticks, &second, null, 0);
            arm_locked(early, (now + 20.msecs).ticks, &first, null, 0);
            arm_locked(removed, (now + 40.msecs).ticks, &cancelled, null, 0);
            assert(cancel_locked(removed));
        }
        assert(wait_for(order, 0x12), "the OS timer lost, reordered or failed to cancel a request");

        // A late worker coalesces ticks, but each period is due again before a one-shot set further off than it.
        // The one-shot takes the counts, because this thread may not look until later ticks have hidden a lost one.
        assert(oneshot_set(late, (get_time() + 10.msecs).ticks, &sample_ticks));
        assert(wait_for(order, 0x122), "a one-shot was lost under running periodic requests");
        assert(atomicLoad(fast_seen) > 1 && atomicLoad(slow_seen) > 1, "a periodic request was lost");
        timer_cancel(fast);
        timer_cancel(slow);

        enum uint burst_count = dispatch_batch_limit + 2;
        static shared uint burst_fired, burst_finished;
        static __gshared ulong burst_deadline;
        static __gshared TimerRequest burst_cancelled, burst_added;

        static void burst_callback(void*)
            => atomicStore(burst_fired, atomicLoad(burst_fired) + 1);

        static void burst_last(void*)
            => atomicStore(burst_finished, atomicLoad(burst_fired));

        static void burst_unexpected(void*)
            => assert(false, "a cancelled callback ran during the batch");

        static void burst_first(void*)
        {
            assert(timer_cancel(burst_cancelled));
            assert(oneshot_set(burst_added, burst_deadline, &burst_last));
        }

        TimerRequest burst_head;
        TimerRequest[burst_count] burst;
        {
            // Arm all equal deadlines together so the worker sees the whole burst on its first pass.
            auto guard = schedule_lock();
            burst_deadline = get_time().ticks;
            _schedule.set(burst_head, burst_deadline, &burst_first);
            _schedule.set(burst_cancelled, burst_deadline, &burst_unexpected);
            foreach (ref request; burst)
                _schedule.set(request, burst_deadline, &burst_callback);
            rearm();
        }
        assert(wait_for(burst_finished, burst_count), "the timer batch lost or reordered due callbacks");
    }
}


private:

version (Espressif)
    alias isr_oneshot_placement = critical;
else
    enum isr_oneshot_placement;

struct Schedule
{
nothrow @nogc:
    ulong wake = ulong.max;
    TimerQueue!TimerRequest requests;

    void set(ref TimerRequest request, ulong deadline, TimerCallback cb, void* context = null, ulong period = 0)
    {
        cancel(request);
        if (cb && deadline != ulong.max)
        {
            request.period = period;
            insert(request, deadline, cb, context);
        }
    }

    bool cancel(ref TimerRequest request)
    {
        if (!request.callback || !requests.remove(request))
            return false;
        request.callback = null;
        return true;
    }

    ulong deadline() const
    {
        immutable next = requests.deadline();
        return next < wake ? next : wake;
    }

    TimerCallback fire(ulong now, out void* context)
    {
        if (now >= wake)
            wake = ulong.max;
        auto request = requests.pop_due(now);
        if (!request)
            return null;

        auto cb = request.callback;
        context = request.context;
        request.callback = null;
        if (request.period)
        {
            immutable next = next_periodic_deadline(request.deadline, request.period, now);
            if (next != ulong.max)
                insert(*request, next, cb, context);
        }
        return cb;
    }

private:
    void insert(ref TimerRequest request, ulong deadline, TimerCallback cb, void* context)
    {
        request.deadline = deadline;
        request.callback = cb;
        request.context = context;
        requests.insert(request);
    }
}

// Each pass checks and halts with interrupts masked: one landing after the check stays pending and ends the halt, then
// runs as the pass unmasks. An earlier wake empties the slot when it fires, so the wake is re-armed every pass.
bool wait_until(alias done, alias now, alias wake_at, alias halt, alias critical)(ulong deadline, ulong margin)
{
    for (;;)
    {
        auto guard = critical();
        if (done())
            return true;
        immutable t = now();
        if (t >= deadline)
            return false;
        if (deadline - t > margin)
        {
            wake_at(deadline);
            halt();
        }
    }
}

struct NoGuard {}
NoGuard no_guard() => NoGuard();

static if (has_oneshot_timer)
{
    enum uint dispatch_batch_limit = 4;
    __gshared Schedule _schedule;
    __gshared bool _dispatching;

    static if (has_timer_compare)
        alias schedule_lock = irq_critical;
    else
        alias schedule_lock = soft_timer_lock;

    bool schedule_init()
    {
        static if (has_timer_compare)
            return true;
        else
            return soft_timer_init(&dispatch_timer);
    }

    bool schedule_ready()
    {
        static if (has_timer_compare)
            return true;
        else
            return soft_timer_ready();
    }

    bool arm_request(ref TimerRequest request, ulong deadline, TimerCallback cb, void* context, ulong period)
    {
        if (!schedule_init())
            return false;
        auto guard = schedule_lock();
        arm_locked(request, deadline, cb, context, period);
        return true;
    }

    void arm_locked(ref TimerRequest request, ulong deadline, TimerCallback cb, void* context, ulong period)
    {
        immutable previous = _schedule.deadline();
        _schedule.set(request, deadline, cb, context, period);
        if (!_dispatching && _schedule.deadline() != previous)
            rearm();
    }

    bool cancel_locked(ref TimerRequest request)
    {
        immutable previous = _schedule.deadline();
        immutable removed = _schedule.cancel(request);
        if (!_dispatching && _schedule.deadline() != previous)
            rearm();
        return removed;
    }

    void rearm()
    {
        static if (has_timer_compare)
            timer_compare_arm(_schedule.deadline());
        else
            soft_timer_rearm(_schedule.deadline());
    }
}
