module urt.async;

import urt.atomic : MemoryOrder, atomicLoad, atomicStore;
import urt.fibre;
import urt.lifetime;
import urt.mem;
import urt.mem.freelist;
import urt.meta.tuple;
import urt.time : Duration, msecs;
import urt.traits;

public import urt.fibre : yield, sleep, aborting, YieldResult;

nothrow @nogc:


void deinit_async()
{
    assert(!waiting, "There are non-terminated fibres... unclean shutdown.");

    while (free_list)
    {
        AsyncCall* t = free_list;
        free_list = free_list.next;
        free(t);
    }
}

Promise!(ReturnType!Fun)* async(alias Fun, size_t stack_size = default_stack_size, Args...)(auto ref Args args)
    if (is(typeof(&Fun) == R function(auto ref Args) nothrow @nogc, R))
{
    return async!stack_size(&Fun, forward!args);
}

// TODO: nice to rework this; maybe make stack_size a not-template-arg, and receive a function call/closure object which stores the args
Promise!(ReturnType!Fun)* async(size_t stack_size = default_stack_size, Fun, Args...)(Fun fun, auto ref Args args)
    if (is_some_function!Fun)
{
    alias Result = ReturnType!Fun;
    Promise!Result* r = cast(Promise!Result*)alloc(Promise!Result.sizeof, Promise!Result.alignof);

    // this shim is used as the entry-point for the async call
    // the function arguments must be copied to the fibre's stack:
    // 1 - we copy the args to this shim object in the calling stack
    // 2 - the shim becomes the entrypoint to the fibre
    // 3 - the shim's entrypoint copies the args from the shim object (calling stack) to the fibre stack
    // 4 - the shim then calls the async function with the args on the fibre stack
    struct Shim
    {
        Tuple!Args calling_args = void;
        Fun fn = void;
        Promise!Result* promise = void;

        static void entry(void* user_data) nothrow @nogc
        {
            Shim* this_ = cast(Shim*)user_data;

            ref Promise!Result r = *this_.promise;
            Tuple!Args args = this_.calling_args.move;
            static if (is(Result == void))
                this_.fn(args.expand);
            else
                r.value = this_.fn(args.expand);
        }
    }
    auto shim = Shim(Tuple!Args(forward!args), fun, r);

    // TODO: DMD bug causes palcement new to fail on x86! uncomment when the bug is fixed...
//    new(*r) Promise!Result(&shim.entry, &shim, stack_size);
    *r = Promise!Result(&shim.entry, &shim, stack_size);
    r.async.fibre.resume();
    return r;
}

void free_promise(T)(ref Promise!T* promise)
{
    assert(promise.state() != PromiseState.pending, "Promise still pending!");
    free(promise);
    promise = null;
}

void async_update()
{
    AsyncWait* wait = waiting;
    while (wait)
    {
        AsyncWait* t = wait;
        wait = wait.next;

        if (t.event)
        {
            t.event.update();
            if (!t.event.ready())
                continue;
        }
        t.call.fibre.resume();
    }
}


// One tick on the 1 kHz OpenWatt FreeRTOS configurations.
enum default_worker_quantum = 1.msecs;

enum WorkerPause : ubyte
{
    timeslice,
    voluntary,
    waiting,
}

struct PreemptibleWorkerPort
{
    // Arm the timer as part of entering the worker context.
    void function(void* context, ref PreemptibleWorker worker, ref Fibre fibre, Duration quantum, uint slice) nothrow @nogc resume;
    void function(void* context) nothrow @nogc disarm;
    void* context;
}

version (FreeRTOS)
    public import urt.driver.freertos.preempt_worker : PreemptibleWorker;
else
// The owner reactor and timer IRQ must run on the same execution context.
struct PreemptibleWorker
{
nothrow @nogc:
    @disable this(ref PreemptibleWorker);
    @disable this(PreemptibleWorker);

    alias Pause = void function(ref PreemptibleWorker, WorkerPause, void*) nothrow @nogc;
    alias Completion = void function(ref PreemptibleWorker, void*) nothrow @nogc;

    bool init(PreemptibleWorkerPort port, size_t stack_size)
    {
        if (_port.resume || !port.resume || !port.disarm || stack_size == 0)
            return false;
        _port = port;
        _stack_size = stack_size;
        return true;
    }

    // The timeslice callback runs in IRQ context before the port parks the worker.
    bool start(FibreEntryFunc handler, void* user_data, Pause on_pause, Completion on_completion, Duration quantum = default_worker_quantum)
    {
        if (!_port.resume || !handler || pending() || is_in_fibre() || quantum <= Duration.zero)
            return false;
        if (_fibre is null)
        {
            auto fibre = alloc!Fibre(&run, &on_fibre_yield, cast(void*)&this, _stack_size);
            if (fibre is null)
                return false;
            if (!fibre.valid())
            {
                free(fibre);
                return false;
            }
            _fibre = fibre;
        }
        else
            _fibre.recycle(&run, cast(void*)&this);

        _handler = handler;
        _user_data = user_data;
        _on_pause = on_pause;
        _on_completion = on_completion;
        atomicStore!(MemoryOrder.release)(_state, State.paused);
        return resume(quantum);
    }

    bool resume(Duration quantum = default_worker_quantum)
    {
        if (state() != State.paused || is_in_fibre() || quantum <= Duration.zero)
            return false;

        if (_wait !is null)
        {
            _wait.update();
            if (!_wait.ready())
                return false;
            _wait = null;
        }

        ++_slice;
        if (_slice == 0)
            ++_slice;
        _port.resume(_port.context, this, *_fibre, quantum, _slice);
        _port.disarm(_port.context);

        assert(state() == State.parking);
        if (_fibre.is_finished())
        {
            auto completion = _on_completion;
            auto data = _user_data;
            atomicStore!(MemoryOrder.release)(_state, State.idle);
            if (completion)
                completion(this, data);
            return true;
        }

        if (_pause != WorkerPause.timeslice && _on_pause)
            _on_pause(this, _pause, _user_data);
        atomicStore!(MemoryOrder.release)(_state, State.paused);
        return true;
    }

    bool submit(FibreEntryFunc handler, void* user_data, Completion on_completion)
        => start(handler, user_data, null, on_completion);

    // An accepted timer IRQ must switch back to the main fibre at IRQ exit.
    bool preempt_from_interrupt(uint slice)
    {
        if (state() != State.running || slice != _slice || !is_in_fibre() || &get_fibre() !is _fibre)
            return false;

        _pause = WorkerPause.timeslice;
        atomicStore!(MemoryOrder.release)(_state, State.parking);
        if (_on_pause)
            _on_pause(this, _pause, _user_data);
        return true;
    }

    // A port calls this once a timeslice-parked worker is back in its fibre and its timer can no longer park it.
    void unparked()
    {
        assert(state() == State.paused && _pause == WorkerPause.timeslice);
        enter();
    }

    bool pending() const
        => state() != State.idle;

    // A parked call still owns its stack and resources.
    bool deinit()
    {
        if (pending())
            return false;
        if (_fibre !is null)
        {
            free(_fibre);
            _fibre = null;
        }
        _port = PreemptibleWorkerPort.init;
        return true;
    }

    ~this()
    {
        if (!deinit())
            assert(0, "Preemptible worker still owns a running call");
    }

private:
    enum State : uint
    {
        idle,
        paused,
        running,
        parking,
    }

    PreemptibleWorkerPort _port;
    Fibre* _fibre;
    size_t _stack_size;
    FibreEntryFunc _handler;
    void* _user_data;
    Pause _on_pause;
    Completion _on_completion;
    AwakenEvent _wait;
    shared State _state;
    uint _slice;
    WorkerPause _pause;

    State state() const
        => atomicLoad!(MemoryOrder.acquire)(_state);

    // Only the worker publishes running, so a timer IRQ while it switches in cannot park it.
    void enter()
    {
        atomicStore!(MemoryOrder.release)(_state, State.running);
    }

    static void run(void* context)
    {
        auto self = cast(PreemptibleWorker*)context;
        self.enter();
        self._handler(self._user_data);
        atomicStore!(MemoryOrder.release)(self._state, State.parking);
    }

    static ResumeHandler on_fibre_yield(ref Fibre fibre, AwakenEvent event)
    {
        auto self = cast(PreemptibleWorker*)fibre.user_data;
        if (self.state() != State.running)
            return null;
        atomicStore!(MemoryOrder.release)(self._state, State.parking);
        self._wait = event;
        self._pause = event is null ? WorkerPause.voluntary : WorkerPause.waiting;
        return &self.enter;
    }
}

enum PromiseState
{
    pending,
    ready,
    failed
}

struct Promise(Result)
{
nothrow @nogc:

    // construct using `async()` functions...
    this() @disable;
    this(ref typeof(this)) @disable; // disable copy constructor
    this(typeof(this)) @disable; // disable move constructor

    // HACK: delete this when the placement new bug is fixed!
    void opAssign(typeof(this) rh)
    {
        this.async = rh.async;
        rh.async = null;
        static if (!is(Result == void))
            this.value = rh.value.move;
    }

    ~this()
    {
        if (async)
        {
            assert(async.fibre.is_finished());
            async.next = free_list;
            free_list = async;
        }
    }

    PromiseState state() const
    {
        if (async.fibre.was_aborted())
            return PromiseState.failed;
        else if (async.fibre.is_finished())
            return PromiseState.ready;
        else
            return PromiseState.pending;
    }

    bool finished() const
        => state() != PromiseState.pending;

    ref Result result()
    {
        assert(state() == PromiseState.ready, "Promise not fulfilled!");
        static if (!is(Result == void))
            return value;
    }

    void abort()
    {
        assert(state() == PromiseState.pending, "Promise already fulfilled!");
        async.fibre.abort();
    }

private:
    AsyncCall* async;
    static if (!is(Result == void))
        Result value;

    this(void function(void*) nothrow @nogc entry, void* user_data, size_t stack_size = default_stack_size)
    {
        if (free_list)
        {
            async = free_list;
            free_list = async.next;

            // TODO: if we end up with a pool of mixed stack sizes; maybe we want to find the smallest one that fits the requested stack...
            assert(async.fibre.stack_size >= stack_size, "Stack size too small!");
            async.fibre.reset();
        }
        else
            async = alloc!AsyncCall(stack_size);
        async.set_entry(entry, user_data);

        // TODO: HACK, this should be void-init, and then result emplaced at the assignment
        //       ...but palcement new doesn't work with default initialisation yet!
        static if (!is(Result == void))
            value = Result.init;
    }
}


unittest
{
    // Test simple case
    static int fun(int a, int b) nothrow @nogc
    {
        return a + b;
    }

    auto p = async!fun(1, 2);
    assert(p.state() == PromiseState.ready);
    assert(p.result() == 3);
    free_promise(p);
    p = async!fun(10, 20);
    assert(p.state() == PromiseState.ready);
    assert(p.result() == 30);
    free_promise(p);

    // Test with yielding
    __gshared int val = 0;
    static int fun_yield() nothrow @nogc
    {
        val = 1;
        yield();
        val = 2;
        yield();
        val = 3;
        return 4;
    }

    auto p_yield = async(&fun_yield);
    assert(p_yield.state() == PromiseState.pending);
    assert(val == 1);
    async_update();
    assert(p_yield.state() == PromiseState.pending);
    assert(val == 2);
    async_update();
    assert(p_yield.state() == PromiseState.ready);
    assert(val == 3);
    assert(p_yield.result() == 4);
    free_promise(p_yield);

    // aborting a pending promise runs the fibre out through its own abort path
    __gshared bool unwound = false;
    static int fun_abort() nothrow @nogc
    {
        val = 1;
        if (yield() == YieldResult.aborted)
        {
            unwound = true;
            return -1;
        }
        return 0;
    }

    auto p_abort = async(&fun_abort);
    assert(p_abort.state() == PromiseState.pending);
    assert(waiting !is null);
    p_abort.abort();
    assert(p_abort.state() == PromiseState.failed);
    assert(unwound);
    assert(waiting is null, "aborted fibre left a wait entry behind");
    free_promise(p_abort);
}


private:

import urt.util : InPlace, Default;

struct AsyncCall
{
    Fibre fibre = void;
    union {
        AsyncCall* next;
        void* user_data;
    }
    void function(void*) nothrow @nogc user_entry;

nothrow @nogc:
    this() @disable;
    this(ref typeof(this)) @disable; // disable copy constructor
    this(typeof(this)) @disable;     // disable move constructor

    void set_entry(void function(void*) nothrow @nogc entry, void* user_data)
    {
        this.user_entry = entry;
        this.user_data = user_data;
    }

    this(size_t stack_size)
    {
        emplace(&fibre, &this.entry, &do_yield, cast(void*)&this, stack_size);
    }

    static void entry(void* p)
    {
        AsyncCall* this_ = cast(AsyncCall*)p;
        this_.user_entry(this_.user_data);
    }
}

struct AsyncWait
{
nothrow @nogc:

    AsyncWait* next;
    AsyncCall* call;
    AwakenEvent event;

    void resume()
    {
        AsyncCall* call = this.call;

        if (waiting == &this)
            waiting = this.next;
        else
        {
            for (AsyncWait* t = waiting; t; t = t.next)
            {
                if (t.next == &this)
                {
                    t.next = this.next;
                    break;
                }
            }
        }
        waiting_pool.free(&this);

        call.fibre.resume();
    }
}


__gshared FreeList!AsyncWait waiting_pool;
__gshared AsyncWait* waiting;   // list of active yielded/waiting fibres
__gshared AsyncCall* free_list;  // free-list of AsyncCall objects

ResumeHandler do_yield(ref Fibre yielding, AwakenEvent awaken_event)
{
    AsyncWait* wait = waiting_pool.alloc();
    wait.call = cast(AsyncCall*)yielding.user_data;
    wait.event = awaken_event;
    wait.next = waiting;
    waiting = wait;

    return &wait.resume;
}


version (FreeRTOS) {}
else unittest
{
    import urt.time : usecs;

    static class TestEvent : AwakenEvent
    {
    nothrow @nogc:
        bool signaled;

        override bool ready()
            => signaled;
    }

    static struct TestPort
    {
    nothrow @nogc:
        PreemptibleWorker* worker;
        TestEvent event;
        WorkerPause[3] pauses;
        Duration quantum;
        uint slice;
        size_t enters, disarms, notifications, completions, progress;
        bool armed;

        static void enter(void* context, ref PreemptibleWorker worker, ref Fibre fibre, Duration quantum, uint slice)
        {
            auto test = cast(TestPort*)context;
            assert(!test.armed);
            assert(!worker.preempt_from_interrupt(slice));
            test.armed = true;
            test.quantum = quantum;
            test.slice = slice;
            ++test.enters;
            fibre.resume();
        }

        static void disarm(void* context)
        {
            auto test = cast(TestPort*)context;
            assert(test.armed);
            test.armed = false;
            ++test.disarms;
        }

        static void paused(ref PreemptibleWorker worker, WorkerPause reason, void* context)
        {
            auto test = cast(TestPort*)context;
            assert(test.armed == (reason == WorkerPause.timeslice));
            assert(!worker.resume());
            test.pauses[test.notifications++] = reason;
        }

        static void completed(ref PreemptibleWorker worker, void* context)
        {
            auto test = cast(TestPort*)context;
            assert(!worker.pending() && !test.armed);
            ++test.completions;
        }

        static void run(void* context)
        {
            auto test = cast(TestPort*)context;
            ++test.progress;
            yield();
            ++test.progress;

            assert(!test.worker.preempt_from_interrupt(test.slice - 1));
            assert(test.worker.preempt_from_interrupt(test.slice));
            assert(!test.worker.preempt_from_interrupt(test.slice));
            // Simulate the port's handoff after the accepted interrupt.
            yield();
            assert(!test.worker.preempt_from_interrupt(test.slice));
            test.worker.unparked();
            ++test.progress;

            yield(test.event);
            ++test.progress;
        }

        static void finish_now(void* context)
        {
            ++(cast(TestPort*)context).progress;
        }
    }

    auto event = InPlace!TestEvent(Default);
    PreemptibleWorker worker;
    TestPort test;
    test.worker = &worker;
    test.event = event;

    auto port = PreemptibleWorkerPort(&TestPort.enter, &TestPort.disarm, &test);
    assert(worker.init(port, size_t.max));
    assert(!worker.start(&TestPort.run, &test, &TestPort.paused, &TestPort.completed));
    assert(!worker.pending() && test.enters == 0);
    assert(worker.deinit());

    assert(worker.init(port, default_stack_size));
    assert(!worker.resume());
    assert(!worker.start(&TestPort.run, &test, &TestPort.paused, &TestPort.completed, Duration.zero));

    assert(worker.start(&TestPort.run, &test, &TestPort.paused, &TestPort.completed));
    assert(test.progress == 1 && test.quantum == 1.msecs);
    assert(test.notifications == 1 && test.pauses[0] == WorkerPause.voluntary);
    assert(!worker.deinit() && !worker.preempt_from_interrupt(test.slice));

    assert(worker.resume(250.usecs));
    assert(test.progress == 2 && test.quantum == 250.usecs);
    assert(test.notifications == 2 && test.pauses[1] == WorkerPause.timeslice);

    assert(worker.resume());
    assert(test.progress == 3 && test.quantum == 1.msecs);
    assert(test.notifications == 3 && test.pauses[2] == WorkerPause.waiting);
    assert(!worker.resume() && test.enters == 3);

    test.event.signaled = true;
    assert(worker.resume(2.msecs));
    assert(test.progress == 4 && test.completions == 1);
    assert(!worker.pending() && !worker.resume());

    assert(worker.start(&TestPort.finish_now, &test, null, &TestPort.completed, 3.msecs));
    assert(test.progress == 5 && test.completions == 2 && test.quantum == 3.msecs);
    assert(test.enters == 5 && test.disarms == 5);
    assert(worker.deinit());
}
