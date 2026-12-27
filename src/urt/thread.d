module urt.thread;

import urt.mem;

nothrow @nogc:


version (Windows)       enum ThreadsSupported = true;
else version (Posix)    enum ThreadsSupported = true;
else version (FreeRTOS) enum ThreadsSupported = true;
else                    enum ThreadsSupported = false;


alias Thread      = void*;
alias ThreadId    = size_t;
alias ThreadEntry = void delegate() nothrow @nogc;


ThreadId current_thread_id()
{
    version (Windows)
    {
        import urt.internal.sys.windows.winbase : GetCurrentThreadId;
        return GetCurrentThreadId();
    }
    else version (Posix)
        return cast(ThreadId)pthread_self();
    else version (FreeRTOS)
    {
        import urt.internal.sys.freertos : xTaskGetCurrentTaskHandle;
        return cast(ThreadId)xTaskGetCurrentTaskHandle();
    }
    else
    {
        import urt.driver.irq : has_smp;
        static if (has_smp)
        {
            import urt.driver.irq : cpu_id;
            return cpu_id();
        }
        else
            return 0;
    }
}

// Until set_main_thread() is called, every thread is considered main; single-threaded
// targets and test harnesses need no setup.
void set_main_thread()
{
    _main_thread = current_thread_id();
    _main_thread_set = true;
}

bool is_main_thread()
    => !_main_thread_set || current_thread_id() == _main_thread;


// Each successful spawn owns one join. Join exactly once, even if the thread has already exited.
// stack_size = 0: platform default (Windows: 1MB; POSIX: ~8MB; FreeRTOS: 4096 bytes).
Thread thread_spawn(ThreadEntry entry, size_t stack_size = 0)
{
    version (FreeRTOS)
    {
        auto entry_ptr = alloc!JoinState();
        if (!entry_ptr)
            return null;
        if (!entry_ptr.finished.init())
        {
            free(entry_ptr);
            return null;
        }
        entry_ptr.entry = entry;
    }
    else
    {
        auto entry_ptr = alloc!ThreadEntry();
        if (!entry_ptr)
            return null;
        *entry_ptr = entry;
    }

    Thread handle;
    version (Windows)
    {
        import urt.internal.sys.windows.winbase : CreateThread;
        handle = CreateThread(null, stack_size, &_win_entry, entry_ptr, 0, null);
    }
    else version (Posix)
    {
        pthread_t tid;
        int err;
        if (stack_size == 0)
        {
            err = pthread_create(&tid, null, &_posix_entry, entry_ptr);
        }
        else
        {
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            pthread_attr_setstacksize(&attr, stack_size);
            err = pthread_create(&tid, &attr, &_posix_entry, entry_ptr);
            pthread_attr_destroy(&attr);
        }
        handle = (err == 0) ? cast(Thread)tid : null;
    }
    else version (FreeRTOS)
    {
        import urt.internal.sys.freertos;
        UBaseType_t prio = uxTaskPriorityGet(null);   // inherit current task's priority
        uint stack = stack_size ? cast(uint)stack_size : 4096;
        if (xTaskCreate(&_freertos_entry, "urt", stack, entry_ptr, prio, null) == pdPASS)
            handle = entry_ptr;
        else
            entry_ptr.finished.destroy();
    }
    else
        assert(false, "thread_spawn not supported on this target");

    if (!handle)
    {
        free(entry_ptr);
        return null;
    }
    return handle;
}

void thread_join(Thread t)
{
    if (!t)
        return;
    version (Windows)
    {
        import urt.internal.sys.windows.winbase : WaitForSingleObject, CloseHandle, INFINITE;
        WaitForSingleObject(t, INFINITE);
        CloseHandle(t);
    }
    else version (Posix)
        pthread_join(cast(pthread_t)t, null);
    else version (FreeRTOS)
    {
        auto state = cast(JoinState*)t;
        state.finished.wait();
        state.release();
    }
    else
        return;
}


private:

__gshared ThreadId _main_thread;
__gshared bool _main_thread_set;

version (Windows)
{
    extern(Windows) uint _win_entry(void* arg) nothrow @nogc
    {
        auto entry_ptr = cast(ThreadEntry*)arg;
        ThreadEntry entry = *entry_ptr;
        free(entry_ptr);
        entry();
        return 0;
    }
}
else version (Posix)
{
    extern(C) void* _posix_entry(void* arg) nothrow @nogc
    {
        auto entry_ptr = cast(ThreadEntry*)arg;
        ThreadEntry entry = *entry_ptr;
        free(entry_ptr);
        entry();
        return null;
    }
}
else version (FreeRTOS)
{
    // A task may finish before spawn returns. The worker and its single joiner
    // each hold a reference so a wake cannot destroy an in-progress signal.
    struct JoinState
    {
        import urt.sync.semaphore : Semaphore;

        ThreadEntry entry;
        Semaphore finished;
        shared uint refs = 2;

        void release() nothrow @nogc
        {
            import urt.atomic : atomicFetchSub;
            if (atomicFetchSub(refs, 1u) == 1)
            {
                finished.destroy();
                free(&this);
            }
        }
    }

    extern(C) void _freertos_entry(void* arg) nothrow @nogc
    {
        import urt.internal.sys.freertos : vTaskDelete;
        auto state = cast(JoinState*)arg;
        state.entry();
        state.finished.signal();
        state.release();
        vTaskDelete(null);
    }
}


// --- Platform bindings --------------------------------------------------

version (Posix)
{
    extern(C) nothrow @nogc:

    // pthread_t -- typedef varies by impl. Linux glibc: unsigned long.
    // Darwin: _opaque_pthread_t*.
    alias pthread_t = void*;

    // pthread_attr_t -- opaque, platform-sized.
    // Linux: 56 bytes (x86_64), 36 (x86). Darwin: 56 (64-bit), 36 (32-bit).
    // Conservative ceilings below.
    version (linux)
    {
        static if (size_t.sizeof == 8)
            struct pthread_attr_t { align(8) ubyte[64] _; }
        else
            struct pthread_attr_t { align(4) ubyte[36] _; }
    }
    else version (Darwin)
    {
        static if (size_t.sizeof == 8)
            struct pthread_attr_t { align(8) ubyte[64] _; }
        else
            struct pthread_attr_t { align(4) ubyte[40] _; }
    }
    else
        static assert(false, "pthread_attr_t size not configured for this POSIX target");

    alias PthreadStart = extern(C) void* function(void*) nothrow @nogc;
    pthread_t pthread_self();
    int pthread_create(pthread_t*, const(pthread_attr_t)*, PthreadStart, void*);
    int pthread_join(pthread_t, void**);
    int pthread_attr_init(pthread_attr_t*);
    int pthread_attr_destroy(pthread_attr_t*);
    int pthread_attr_setstacksize(pthread_attr_t*, size_t);
}


version (Windows)    enum _has_smoke = true;
else version (Posix) enum _has_smoke = true;
else version (StockFreeRTOS) enum _has_smoke = true;
else                 enum _has_smoke = false;

static if (_has_smoke)
{
    import urt.atomic;

    unittest
    {
        static shared int _smoke_counter;

        atomicStore(_smoke_counter, 0);
        version (StockFreeRTOS)
        {
            // Too small for a native stack. The creation failure must release its join state.
            assert(thread_spawn(() nothrow @nogc { assert(false); }, 1) is null);
        }
        Thread t = thread_spawn(() nothrow @nogc { atomicFetchAdd(_smoke_counter, 1); });
        assert(t !is null);
        thread_join(t);
        assert(atomicLoad(_smoke_counter) == 1);

        static shared bool _worker_is_main;

        assert(is_main_thread());
        set_main_thread();
        assert(is_main_thread());
        t = thread_spawn(() nothrow @nogc { atomicStore(_worker_is_main, is_main_thread()); });
        assert(t !is null);
        thread_join(t);
        assert(!atomicLoad(_worker_is_main));

        version (StockFreeRTOS)
        {
            import urt.fibre : Fibre, aborting, is_in_fibre, yield;
            import urt.sync.semaphore : Semaphore;
            import urt.time : seconds;

            static struct Owner
            {
            nothrow @nogc:
                Semaphore ready;
                uint phase;

                void run()
                {
                    assert(is_in_fibre());
                    ++phase;
                    yield();
                    ++phase;
                }

                void child()
                {
                    assert(!is_in_fibre() && !aborting());
                    auto f = Fibre(&run, null, 4096);
                    f.resume();
                    assert(phase == 1);
                    f.resume();
                    assert(f.is_finished && phase == 2);
                    ready.signal();
                }
            }

            Owner parent, child;
            assert(child.ready.init());
            scope(exit) child.ready.destroy();
            auto parked = Fibre(&parent.run, null, 4096);
            parked.resume();
            t = thread_spawn(&child.child, 8192);
            assert(t !is null && child.ready.wait(seconds(2)));
            thread_join(t);
            assert(parent.phase == 1);
            parked.resume();
            assert(parked.is_finished && parent.phase == 2);
        }
    }
}
