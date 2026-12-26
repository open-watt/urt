module urt.sync.event;

import urt.atomic;
import urt.attribute : critical;
import urt.time;


// Manual-reset event ("latch"). Holds a single sticky bit:
//   - set()    flips the bit to true and wakes ALL current waiters.
//   - reset()  flips the bit back to false.
//   - wait()   returns immediately if set, otherwise blocks until set.
//              Does NOT clear the bit -- subsequent wait()s see it set
//              until reset() is called explicitly.

struct Event
{
nothrow @nogc:
    @disable this(this);

    bool init()
    {
        version (Windows)
        {
            _internal = CreateEventA(null, 1, 0, null);   // bManualReset=TRUE, initial=FALSE
            return _internal !is null;
        }
        else version (linux)
        {
            import urt.mem;
            LinuxEvent* p = alloc!LinuxEvent(MemFlags.fast);
            if (!p)
                return false;
            if (pthread_mutex_init(&p.m, null) != 0)
            {
                free(p);
                return false;
            }
            if (!init_monotonic_cond(&p.c))
            {
                pthread_mutex_destroy(&p.m);
                free(p);
                return false;
            }
            _internal = p;
            return true;
        }
        else version (FreeRTOS)
        {
            import urt.internal.sys.freertos;
            _internal = xEventGroupCreate();
            return _internal !is null;
        }
        else version (BareMetal)
        {
            atomicStore(*cast(shared(uint)*)&_internal, 0u);
            return true;
        }
        else
            static assert(false, "Event not implemented for this platform");
    }

    void destroy()
    {
        version (Windows)
        {
            import urt.internal.sys.windows.winbase : CloseHandle;
            if (_internal)
            {
                CloseHandle(_internal);
                _internal = null;
            }
        }
        else version (linux)
        {
            import urt.mem;
            if (_internal)
            {
                auto p = cast(LinuxEvent*)_internal;
                pthread_cond_destroy(&p.c);
                pthread_mutex_destroy(&p.m);
                free(p);
                _internal = null;
            }
        }
        else version (FreeRTOS)
        {
            import urt.internal.sys.freertos;
            if (_internal)
            {
                vEventGroupDelete(_internal);
                _internal = null;
            }
        }
        else version (BareMetal)
        {
            // nothing to free
        }
    }

    void set()
    {
        version (Windows)
            SetEvent(_internal);
        else version (linux)
        {
            auto p = cast(LinuxEvent*)_internal;
            pthread_mutex_lock(&p.m);
            p.flag = true;
            pthread_cond_broadcast(&p.c);
            pthread_mutex_unlock(&p.m);
        }
        else version (FreeRTOS)
        {
            import urt.internal.sys.freertos;
            xEventGroupSetBits(_internal, 1);
        }
        else version (BareMetal)
            atomicStore!(MemoryOrder.release)(*cast(shared(uint)*)&_internal, 1u);
    }

    void reset()
    {
        version (Windows)
            ResetEvent(_internal);
        else version (linux)
        {
            auto p = cast(LinuxEvent*)_internal;
            pthread_mutex_lock(&p.m);
            p.flag = false;
            pthread_mutex_unlock(&p.m);
        }
        else version (FreeRTOS)
        {
            import urt.internal.sys.freertos;
            xEventGroupClearBits(_internal, 1);
        }
        else version (BareMetal)
            atomicStore!(MemoryOrder.release)(*cast(shared(uint)*)&_internal, 0u);
    }

    void wait()
    {
        version (Windows)
        {
            import urt.internal.sys.windows.winbase : WaitForSingleObject, INFINITE;
            WaitForSingleObject(_internal, INFINITE);
        }
        else version (linux)
        {
            auto p = cast(LinuxEvent*)_internal;
            pthread_mutex_lock(&p.m);
            while (!p.flag)
                pthread_cond_wait(&p.c, &p.m);
            pthread_mutex_unlock(&p.m);
        }
        else version (FreeRTOS)
        {
            import urt.internal.sys.freertos;
            xEventGroupWaitBits(_internal, 1, pdFALSE, pdFALSE, portMAX_DELAY);
        }
        else version (BareMetal)
        {
            import urt.driver.timer : timer_wait;
            timer_wait!(() => try_wait())(ulong.max);
        }
    }

    bool wait(Duration timeout)
    {
        if (timeout <= Duration.zero)
            return try_wait();

        version (Windows)
        {
            import urt.internal.sys.windows.winbase : WaitForSingleObject, WAIT_OBJECT_0, INFINITE;
            long ms = timeout.as!"msecs";
            while (ms >= INFINITE)
            {
                if (WaitForSingleObject(_internal, INFINITE - 1) == WAIT_OBJECT_0)
                    return true;
                ms -= INFINITE - 1;
            }
            return WaitForSingleObject(_internal, cast(uint)ms) == WAIT_OBJECT_0;
        }
        else version (linux)
        {
            auto p = cast(LinuxEvent*)_internal;
            timespec ts;
            clock_gettime(CLOCK_MONOTONIC, &ts);
            long add_ns = timeout.as!"nsecs";
            ts.tv_sec  += cast(time_t)(add_ns / 1_000_000_000);
            ts.tv_nsec += cast(typeof(ts.tv_nsec))(add_ns % 1_000_000_000);
            if (ts.tv_nsec >= 1_000_000_000)
            {
                ts.tv_sec  += 1;
                ts.tv_nsec -= 1_000_000_000;
            }
            pthread_mutex_lock(&p.m);
            int rc = 0;
            while (!p.flag && rc == 0)
                rc = pthread_cond_timedwait(&p.c, &p.m, &ts);
            bool got = p.flag;
            pthread_mutex_unlock(&p.m);
            return got;
        }
        else version (FreeRTOS)
        {
            import urt.internal.sys.freertos;
            long ms = timeout.as!"msecs";
            while (ms >= portMAX_DELAY)
            {
                if ((xEventGroupWaitBits(_internal, 1, pdFALSE, pdFALSE, portMAX_DELAY - 1) & 1) != 0)
                    return true;
                ms -= portMAX_DELAY - 1;
            }
            return (xEventGroupWaitBits(_internal, 1, pdFALSE, pdFALSE, cast(TickType_t)ms) & 1) != 0;
        }
        else version (BareMetal)
        {
            import urt.driver.timer : mtime_read, timer_wait;
            return timer_wait!(() => try_wait())(mtime_read() + timeout.ticks);
        }
    }

    bool try_wait()
    {
        version (Windows)
        {
            import urt.internal.sys.windows.winbase : WaitForSingleObject, WAIT_OBJECT_0;
            return WaitForSingleObject(_internal, 0) == WAIT_OBJECT_0;
        }
        else version (linux)
        {
            auto p = cast(LinuxEvent*)_internal;
            pthread_mutex_lock(&p.m);
            bool got = p.flag;
            pthread_mutex_unlock(&p.m);
            return got;
        }
        else version (FreeRTOS)
        {
            import urt.internal.sys.freertos;
            return (xEventGroupGetBits(_internal) & 1) != 0;
        }
        else version (BareMetal)
            return atomicLoad!(MemoryOrder.acquire)(*cast(shared(uint)*)&_internal) != 0;
    }

private:
    void* _internal;
}


// A task notification avoids the timer daemon required by event groups in an ISR.
// Only the task that binds the event may wait or reset. Quiesce senders before destroy.
version (FreeRTOS)
{
    struct SingleWaiterEvent
    {
    nothrow @nogc:
        @disable this(this);

        bool init()
        {
            _waiter = xTaskGetCurrentTaskHandle();
            atomicStore!(MemoryOrder.relaxed)(_signalled, false);
            return _waiter !is null;
        }

        void destroy()
        {
            _waiter = null;
            atomicStore!(MemoryOrder.relaxed)(_signalled, false);
        }

        void set()
        {
            if (cas(&_signalled, false, true) && _waiter !is null)
                xTaskNotifyGive(_waiter);
        }

        @critical bool set_from_isr()
        {
            if (!cas(&_signalled, false, true) || _waiter is null)
                return false;
            BaseType_t woken = pdFALSE;
            vTaskNotifyGiveFromISR(_waiter, &woken);
            version (StockFreeRTOS)
            {
                if (woken != pdFALSE)
                    urt_yield_from_isr();
            }
            return woken != pdFALSE;
        }

        void reset()
        {
            atomicStore!(MemoryOrder.release)(_signalled, false);
            ulTaskNotifyTake(pdTRUE, 0);
        }

        bool wait(Duration timeout)
        {
            if (atomicLoad!(MemoryOrder.acquire)(_signalled))
                return true;
            if (timeout <= Duration.zero)
                return false;
            immutable ns = timeout.as!"nsecs";
            immutable ms = 1 + (ns - 1) / 1_000_000;
            ulTaskNotifyTake(pdTRUE, ms >= portMAX_DELAY ? portMAX_DELAY - 1 : cast(TickType_t)ms);
            return atomicLoad!(MemoryOrder.acquire)(_signalled);
        }

    private:
        import urt.internal.sys.freertos;
        TaskHandle_t _waiter;
        shared bool _signalled;
    }
}
else
    alias SingleWaiterEvent = Event;


version (FreeRTOS) unittest
{
    SingleWaiterEvent event;
    assert(event.init());
    assert(!event.wait(Duration.zero));
    event.set();
    event.set();
    assert(event.wait(Duration.zero));
    assert(event.wait(Duration.zero));
    event.reset();
    assert(!event.wait(Duration.zero));
    assert(!event.wait(msecs(1)));
    event.destroy();
}


unittest
{
    Event e;
    assert(e.init());

    assert(!e.try_wait());
    e.set();
    assert(e.try_wait());

    // sticky -- still set after wait()
    e.wait();
    assert(e.try_wait());

    e.reset();
    assert(!e.try_wait());

    // immediate timeout when unset
    assert(!e.wait(Duration.zero));

    // set + timed wait succeeds
    e.set();
    assert(e.wait(seconds(1)));
    assert(e.try_wait());   // still set

    e.destroy();
}


private:

version (Windows)
{
    extern(Windows) nothrow @nogc:
    void* CreateEventA(void* lpEventAttributes, int bManualReset, int bInitialState, const(char)* lpName);
    int   SetEvent(void* hEvent);
    int   ResetEvent(void* hEvent);
}
else version (linux)
{
    extern(C) nothrow @nogc:

    // pthread_mutex_t / pthread_cond_t -- opaque, platform-sized.
    // glibc <bits/pthreadtypes-arch.h>.
    static if (size_t.sizeof == 8)
    {
        struct pthread_mutex_t { align(8) ubyte[48] _; }   // ceiling; arches vary 40..48
        struct pthread_cond_t  { align(8) ubyte[48] _; }
    }
    else
    {
        struct pthread_mutex_t { align(4) ubyte[32] _; }
        struct pthread_cond_t  { align(4) ubyte[48] _; }
    }

    int pthread_mutex_init(pthread_mutex_t*, const(void)*);
    int pthread_mutex_destroy(pthread_mutex_t*);
    int pthread_mutex_lock(pthread_mutex_t*);
    int pthread_mutex_unlock(pthread_mutex_t*);

    int pthread_cond_init(pthread_cond_t*, const(void)*);
    int pthread_condattr_init(int*);
    int pthread_condattr_setclock(int*, int);
    int pthread_condattr_destroy(int*);
    int pthread_cond_destroy(pthread_cond_t*);
    int pthread_cond_wait(pthread_cond_t*, pthread_mutex_t*);
    int pthread_cond_timedwait(pthread_cond_t*, pthread_mutex_t*, const(timespec)*);
    int pthread_cond_broadcast(pthread_cond_t*);

    // Combined storage. Heap-allocated; pointer lives in Event._internal.
    struct LinuxEvent
    {
        pthread_mutex_t m;
        pthread_cond_t  c;
        bool flag;
    }

    bool init_monotonic_cond(pthread_cond_t* cond) nothrow @nogc
    {
        int attr;
        if (pthread_condattr_init(&attr) != 0)
            return false;
        scope (exit) pthread_condattr_destroy(&attr);
        return pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) == 0 && pthread_cond_init(cond, &attr) == 0;
    }

    import urt.internal.sys.posix : timespec, time_t, clock_gettime, CLOCK_MONOTONIC;
}
