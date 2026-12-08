module urt.driver.soft_timer;

version (Espressif)
    version = SoftwareTimer;
else version (Windows)
    version = SoftwareTimer;
else version (linux)
    version = SoftwareTimer;

version (SoftwareTimer):

import urt.atomic : MemoryOrder, atomicLoad, atomicStore, cas;
import urt.sync.mutex : Mutex, MutexGuard;

version (Espressif) {}
else
{
    import urt.sync.event : Event;
    import urt.system : sleep;
    import urt.thread : thread_spawn;
    import urt.time : Duration, get_time, msecs;
}

nothrow @nogc:

package(urt.driver):

bool soft_timer_ready()
    => atomicLoad!(MemoryOrder.acquire)(_state) == State.ready;

bool soft_timer_init(void function() nothrow @nogc dispatch)
{
    while (!soft_timer_ready())
    {
        if (cas(&_state, State.idle, State.starting))
        {
            _dispatch = dispatch;
            immutable ok = start();
            atomicStore!(MemoryOrder.release)(_state, ok ? State.ready : State.idle);
            return ok;
        }

        version (Espressif)
            vTaskDelay(1);
        else
            sleep(1.msecs);
    }
    return true;
}

MutexGuard soft_timer_lock()
    => _mutex.acquire();

void soft_timer_rearm(ulong deadline)
{
    version (Espressif)
        urt_oneshot_timer_arm(deadline);
    else
    {
        _deadline = deadline;
        _changed.set();
    }
}

private:
enum State : uint
{
    idle,
    starting,
    ready,
}

shared State _state;
__gshared Mutex _mutex;
__gshared void function() nothrow @nogc _dispatch;

bool start()
{
    if (!_mutex.init())
        return false;

    version (Espressif)
    {
        if (urt_oneshot_timer_create())
            return true;
    }
    else if (_changed.init())
    {
        if (thread_spawn(() { run(); }))
            return true;
        _changed.destroy();
    }
    _mutex.destroy();
    return false;
}

version (Espressif)
{
    extern(C) bool urt_oneshot_timer_create();
    extern(C) void urt_oneshot_timer_arm(ulong deadline);
    extern(C) void vTaskDelay(uint ticks);

    extern(C) void urt_oneshot_timer_fired()
        => _dispatch();
}
else
{
    __gshared Event _changed;
    __gshared ulong _deadline = ulong.max;

    void run()
    {
        for (;;)
        {
            ulong deadline;
            {
                auto guard = _mutex.acquire();
                deadline = _deadline;
                _changed.reset();
            }

            immutable now = get_time().ticks;
            if (deadline == ulong.max)
                _changed.wait();
            else if (deadline <= now)
                _dispatch();
            else
            {
                immutable distance = deadline - now;
                auto wait = Duration(distance > long.max ? long.max : cast(long)distance);
                version (Windows)
                    if (wait < 1.msecs)
                        wait = 1.msecs;
                _changed.wait(wait);
            }
        }
    }
}
