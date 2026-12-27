module urt.driver.bk7231.radio_timer;

version (BK7238Radio) version = RadioTimers;
else version (BK7238) version (unittest) version = RadioTimers;
version (RadioTimers):

import urt.driver.irq : irq_critical;
import urt.driver.timer_queue : TimerQueue;
import urt.time : MonoTime, getTime, msecs;

nothrow @nogc:

// beken2_timer_t in the BK7238 SDK has a state word before the magic.
// Timer callbacks run with the MAC service, outside the interrupt guard.
private:

alias Callback = extern(C) void function(void*, void*) nothrow @nogc;

struct Timer
{
    Node* handle;
    Callback callback;
    void* left;
    void* right;
    uint state;
    uint magic;
}

static assert(Timer.sizeof == 24 && Timer.magic.offsetof == 20);

alias Tick = extern(C) void function(void*) nothrow @nogc;

struct Periodic
{
    Node* handle;
    Tick callback;
    void* argument;
    uint state;
}

static assert(Periodic.sizeof == 16 && Periodic.state.offsetof == 12);

struct Node
{
    Node* next;
    Timer* owner;
    Periodic* periodic;
    ulong deadline;
    uint period;
}

// Power save owns the wait, keep and trigger timers. Temperature sampling
// owns the periodic timer and survives a close/reopen of the MAC.
__gshared Node[4] nodes;
__gshared TimerQueue!Node queue;

extern(C) void __wrap_app_set_sema();

package:

MonoTime radio_deadline()
{
    auto guard = irq_critical();
    return queue.front ? MonoTime(queue.deadline) : MonoTime.init;
}

void service_radio_timer(MonoTime now)
{
    Callback callback;
    Tick tick;
    void* left;
    void* right;
    {
        auto guard = irq_critical();
        auto node = queue.pop_due(now.ticks);
        if (!node)
            return;
        if (node.periodic)
        {
            tick = node.periodic.callback;
            left = node.periodic.argument;
            node.deadline = (now + msecs(node.period)).ticks;
            queue.insert(*node);
        }
        else
        {
            node.deadline = 0;
            callback = node.owner.callback;
            left = node.owner.left;
            right = node.owner.right;
        }
    }
    if (tick)
        tick(left);
    else
        callback(left, right);
}

void cancel_radio_timers()
{
    auto guard = irq_critical();
    foreach (ref node; nodes)
    {
        if (node.periodic)
            continue;
        queue.remove(node);
        node.deadline = 0;
    }
}

extern(C):

// The BK7238 fake clock uses 2 ms ticks, independent of OS tick settings.
ulong fclk_get_tick()
{
    import urt.driver.bk7231.timer : mtime_freq_hz, mtime_read;

    return mtime_read() / (mtime_freq_hz / 500);
}

int rtos_init_oneshot_timer(Timer* timer, uint ms, Callback callback, void* left, void* right)
{
    if (!timer || !callback || !ms)
        return -1;
    auto guard = irq_critical();
    Node* slot;
    foreach (ref node; nodes)
    {
        if (node.owner == timer)
            return -1;
        if (!node.owner && !node.periodic)
            slot = &node;
    }
    if (!slot)
        return -1;
    slot.owner = timer;
    slot.period = ms;
    *timer = Timer(slot, callback, left, right, 0, 0xBABA_7231);
    return 0;
}

int rtos_init_timer(Periodic* timer, uint ms, Tick callback, void* argument)
{
    if (!timer || !callback || !ms)
        return -1;
    auto guard = irq_critical();
    Node* slot;
    foreach (ref node; nodes)
    {
        if (node.periodic == timer)
            return -1;
        if (!node.owner && !node.periodic)
            slot = &node;
    }
    if (!slot)
        return -1;
    slot.periodic = timer;
    slot.period = ms;
    *timer = Periodic(slot, callback, argument, 0);
    return 0;
}

int rtos_start_timer(Periodic* timer) => start(timer);
int rtos_reload_timer(Periodic* timer) => start(timer);
int rtos_stop_timer(Periodic* timer) => stop(timer);
int rtos_deinit_timer(Periodic* timer) => deinit(timer);
ubyte rtos_is_timer_running(Periodic* timer)
{
    auto guard = irq_critical();
    return timer && timer.handle && timer.handle.deadline;
}

int rtos_start_oneshot_timer(Timer* timer) => start(timer);
int rtos_stop_oneshot_timer(Timer* timer) => stop(timer);
int rtos_deinit_oneshot_timer(Timer* timer) => deinit(timer);

private extern(D) int start(T)(T* timer)
{
    {
        auto guard = irq_critical();
        if (!timer || !timer.handle)
            return -1;
        auto node = timer.handle;
        queue.remove(*node);
        node.deadline = (getTime() + msecs(node.period)).ticks;
        queue.insert(*node);
    }
    __wrap_app_set_sema();
    return 0;
}

int rtos_oneshot_reload_timer(Timer* timer)
    => rtos_start_oneshot_timer(timer);

private extern(D) int stop(T)(T* timer)
{
    auto guard = irq_critical();
    if (!timer || !timer.handle)
        return -1;
    queue.remove(*timer.handle);
    timer.handle.deadline = 0;
    return 0;
}

private extern(D) int deinit(T)(T* timer)
{
    auto guard = irq_critical();
    if (!timer || !timer.handle)
        return -1;
    queue.remove(*timer.handle);
    *timer.handle = Node.init;
    timer.handle = null;
    timer.state = 2;
    return 0;
}

bool rtos_is_oneshot_timer_init(Timer* timer)
{
    auto guard = irq_critical();
    return timer && timer.handle;
}

bool rtos_is_oneshot_timer_running(Timer* timer)
{
    auto guard = irq_critical();
    return timer && timer.handle && timer.handle.deadline;
}

unittest
{
    static extern(C) void fire(void* left, void* right)
    {
        auto timer = cast(Timer*)left;
        auto hits = cast(uint*)right;
        assert(!rtos_is_oneshot_timer_running(timer));
        ++*hits;
        if (*hits == 1)
            assert(rtos_start_oneshot_timer(timer) == 0);
        else
            assert(rtos_deinit_oneshot_timer(timer) == 0);
    }

    Timer a, b;
    uint hits;
    assert(rtos_init_oneshot_timer(&a, 10, &fire, &a, &hits) == 0);
    assert(rtos_init_oneshot_timer(&b, 1000, &fire, &b, &hits) == 0);
    assert(rtos_start_oneshot_timer(&b) == 0);
    immutable later = radio_deadline();
    assert(rtos_start_oneshot_timer(&a) == 0);
    immutable first = radio_deadline();
    assert(first < later);
    service_radio_timer(MonoTime(first.ticks - 1));
    assert(!hits);
    service_radio_timer(first);
    assert(hits == 1 && rtos_is_oneshot_timer_running(&a));
    service_radio_timer(radio_deadline());
    assert(hits == 2 && !rtos_is_oneshot_timer_init(&a));
    assert(radio_deadline() == later);
    cancel_radio_timers();
    service_radio_timer(later);
    assert(hits == 2 && !radio_deadline());
    assert(rtos_deinit_oneshot_timer(&b) == 0);

    static extern(C) void sample(void* argument)
    {
        ++*cast(uint*)argument;
    }
    Periodic sensor;
    assert(rtos_init_timer(&sensor, 20, &sample, &hits) == 0);
    assert(rtos_start_timer(&sensor) == 0);
    immutable deadline = radio_deadline();
    service_radio_timer(deadline);
    assert(hits == 3 && radio_deadline() == deadline + msecs(20));
    service_radio_timer(radio_deadline());
    assert(hits == 4 && rtos_is_timer_running(&sensor));
    assert(rtos_stop_timer(&sensor) == 0 && !radio_deadline());
    assert(rtos_reload_timer(&sensor) == 0);
    assert(rtos_deinit_timer(&sensor) == 0 && !radio_deadline());
}

version (BK7238Radio)
{
    private alias Handler = extern(C) void function(ubyte) nothrow @nogc;
    private struct TimerParameters
    {
        ubyte channel, divisor;
        uint milliseconds;
        Handler handler;
    }

    private __gshared TimerParameters keep;
    private __gshared bool enabled;

    // Timer 5 is the last 32 kHz counter. I2C owns 3 and 4. Preserve the
    // shared prescaler and use the existing uRT interrupt dispatcher.
    uint bk_timer_ctrl(uint command, void* argument)
    {
        import urt.driver.bk7231.timer : slow_timer_hz, slow_timer_set_oneshot;

        enum enable = 0x0e340001, disable = enable + 1, configure = enable + 2;
        if (!argument)
            return 1;
        auto guard = irq_critical();
        if (command == configure)
        {
            auto p = cast(TimerParameters*)argument;
            if (p.channel != 5 || p.divisor != 1 || !p.handler ||
                p.milliseconds > uint.max / (slow_timer_hz / 1000))
                return 1;
            keep = *p;
            return 0;
        }
        if (*cast(uint*)argument != 5)
            return 1;
        if (command == disable)
        {
            enabled = false;
            slow_timer_set_oneshot(2, 0, null);
            return 0;
        }
        if (command != enable || !keep.handler || !keep.milliseconds)
            return 1;
        enabled = true;
        slow_timer_set_oneshot(2, keep.milliseconds * (slow_timer_hz / 1000), &expire);
        return 0;
    }

    private extern(D) void expire(uint timer)
    {
        import urt.driver.bk7231.timer : slow_timer_hz, slow_timer_set_oneshot;

        {
            auto guard = irq_critical();
            if (!enabled)
                return;
            slow_timer_set_oneshot(timer, keep.milliseconds * (slow_timer_hz / 1000), &expire);
        }
        keep.handler(5);
    }
}
