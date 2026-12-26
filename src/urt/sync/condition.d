module urt.sync.condition;

import urt.sync.mutex : Mutex;
import urt.sync.semaphore : Semaphore;
import urt.time : Duration;

// Task context only. All calls must hold the same mutex. Wait in a predicate
// loop. Registration under that mutex prevents a signal between unlock and
// sleep from being lost. Each waiter owns its semaphore until it relocks.
// A signal under the lock wins until a timed waiter reacquires the lock.
struct Condition
{
nothrow @nogc:
    @disable this(this);

    enum Result { signalled, timeout, no_memory }

    Result wait(ref Mutex mutex)
        => park(mutex, null);

    Result wait(ref Mutex mutex, Duration timeout)
        => park(mutex, &timeout);

    void signal()
    {
        if (first)
        {
            auto w = first;
            unlink(w);
            w.signalled = true;
            w.ready.signal();
        }
    }

    void broadcast()
    {
        while (first)
            signal();
    }

private:
    struct Waiter
    {
        Semaphore ready;
        Waiter* prev;
        Waiter* next;
        bool signalled;
    }

    Waiter* first;
    Waiter* last;

    void unlink(Waiter* w)
    {
        if (w.prev) w.prev.next = w.next;
        else first = w.next;
        if (w.next) w.next.prev = w.prev;
        else last = w.prev;
    }

    Result park(ref Mutex mutex, const Duration* timeout)
    {
        Waiter w;
        if (!w.ready.init())
            return Result.no_memory;
        scope(exit) w.ready.destroy();

        w.prev = last;
        if (last) last.next = &w;
        else first = &w;
        last = &w;

        mutex.unlock();
        if (timeout) w.ready.wait(*timeout);
        else w.ready.wait();
        mutex.lock();

        // A signal delivered while relocking wins the race against timeout.
        if (w.signalled)
            return Result.signalled;
        unlink(&w);
        return Result.timeout;
    }
}


version (Windows) version = TestCondition;
else version (linux) version = TestCondition;
else version (StockFreeRTOS) version = TestCondition;

version (TestCondition) unittest
{
    import urt.thread : Thread, thread_spawn, thread_join;
    import urt.time : msecs, seconds;

    static struct Group
    {
    nothrow @nogc:
        Mutex mutex;
        Condition condition;
        Semaphore ready;
        uint permits;
        uint passed;

        void wait_for_permit()
        {
            auto guard = mutex.acquire();
            ready.signal();
            while (!permits)
                assert(condition.wait(mutex, seconds(2)) == Condition.Result.signalled);
            --permits;
            ++passed;
            ready.signal();
        }
    }

    Group group;
    assert(group.mutex.init());
    scope(exit) group.mutex.destroy();
    assert(group.ready.init());
    scope(exit) group.ready.destroy();
    {
        auto guard = group.mutex.acquire();
        group.condition.signal();
        assert(group.condition.wait(group.mutex, msecs(1)) == Condition.Result.timeout);
        assert(!group.condition.first && !group.condition.last);
    }

    Thread[3] tasks;
    foreach (ref task; tasks)
    {
        task = thread_spawn(&group.wait_for_permit);
        assert(task !is null);
    }
    foreach (i; 0 .. tasks.length)
        assert(group.ready.wait(seconds(2)));
    {
        auto guard = group.mutex.acquire();
        group.permits = 1;
        group.condition.signal();
    }
    assert(group.ready.wait(seconds(2)));
    {
        auto guard = group.mutex.acquire();
        assert(group.passed == 1);
        group.permits = 2;
        group.condition.broadcast();
    }
    foreach (task; tasks)
        thread_join(task);
    assert(group.passed == tasks.length);
    assert(!group.condition.first && !group.condition.last);
}


version (linux) version (unittest)
{
    private extern(C) int pthread_kill(void* thread, int signal) nothrow @nogc;
    private extern(C) void interrupt_wait(int) nothrow @nogc
    {
        import urt.atomic : atomicFetchAdd;
        atomicFetchAdd(interrupts, 1u);
    }
    private shared uint interrupts;

    unittest
    {
        import urt.atomic : atomicLoad;
        import urt.internal.sys.posix : sigaction, sigaction_t, sigemptyset;
        import urt.thread : thread_join, thread_spawn;
        import urt.time : getTime, msecs, seconds;

        enum usr1 = 10;
        sigaction_t action, saved;
        sigemptyset(&action.sa_mask);
        action.sa_handler = &interrupt_wait;
        assert(sigaction(usr1, &action, &saved) == 0);
        scope(exit) sigaction(usr1, &saved, null);

        static struct Test
        {
        nothrow @nogc:
            Mutex mutex;
            Condition cv;
            Semaphore ready, done;
            Duration elapsed;
            Condition.Result result;
            int scenario;

            void run()
            {
                auto guard = mutex.acquire();
                ready.signal();
                auto start = getTime();
                result = scenario == 0 ? cv.wait(mutex) :
                    cv.wait(mutex, msecs(scenario == 1 ? 200 : 10));
                elapsed = getTime() - start;
                done.signal();
            }
        }

        Test test;
        assert(test.mutex.init());
        scope(exit) test.mutex.destroy();
        assert(test.ready.init());
        scope(exit) test.ready.destroy();
        assert(test.done.init());
        scope(exit) test.done.destroy();
        foreach (i; 0 .. 3)
        {
            test.scenario = i;
            auto t = thread_spawn(&test.run);
            assert(t && test.ready.wait(seconds(2)));
            {
                // Registration precedes unlock. Keep the third waiter from
                // relocking until well after its ten millisecond timeout.
                auto guard = test.mutex.acquire();
                assert(test.cv.first && test.cv.first == test.cv.last);
                if (i == 2)
                {
                    assert(!test.done.wait(msecs(50)));
                    test.cv.signal();
                }
            }
            if (i < 2)
            {
                auto before = atomicLoad(interrupts);
                // A fresh relative timeout on every interruption would
                // prevent the second waiter finishing during this train.
                foreach (attempt; 0 .. 50)
                {
                    if (test.done.wait(msecs(20)))
                    {
                        assert(i == 1);
                        break;
                    }
                    assert(pthread_kill(t, usr1) == 0);
                    if (i == 0 && attempt == 2)
                    {
                        assert(!test.done.wait(msecs(20)));
                        auto guard = test.mutex.acquire();
                        assert(test.cv.first);
                        test.cv.signal();
                        break;
                    }
                    assert(attempt < 49);
                }
                assert(atomicLoad(interrupts) > before);
            }
            thread_join(t);
            if (i != 1)
                assert(test.done.try_wait());
            if (i == 1)
                assert(test.result == Condition.Result.timeout && test.elapsed >= msecs(200));
            else
                assert(test.result == Condition.Result.signalled);
            assert(!test.cv.first && !test.cv.last);
        }
    }
}
