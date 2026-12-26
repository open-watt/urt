module urt.fibre;

import urt.mem;
import urt.time;
import urt.util : max;

version (Windows)
    version = UseWindowsFibreAPI;

debug
{
    enum default_stack_size = 64*1024;
    enum guard_band = 1024;
}
else
{
    enum default_stack_size = 16*1024;
    enum guard_band = 0;
}

nothrow @nogc:


enum YieldResult : ubyte
{
    resumed,
    aborted
}

extern(C++) class AwakenEvent
{
extern(D):
nothrow @nogc:
    abstract bool ready() { return true; }
    void update() {}
}

alias FibreEntryFunc = void function(void*) nothrow @nogc;
alias FibreEntryDelegate = void delegate() nothrow @nogc;
alias ResumeHandler = void delegate() nothrow @nogc;
alias YieldHandler = ResumeHandler function(ref Fibre yielding, AwakenEvent awaken_event) nothrow @nogc;

enum abort_yield_limit = 1000;

struct Fibre
{
nothrow @nogc:

    this() @disable;
    this(ref typeof(this)) @disable;    // disable copy
    this(typeof(this)) @disable;        // disable move

    this(size_t stack_size)
    {
        if (!main_fibre)
            main_fibre = co_active();

        // TODO: i think it's a bug that this stuff isn't initialised!
        is_delegate = false;
        abort_requested = false;
        finished = true; // init in a state ready to be recycled...
        aborted = false;
        abort_yields = 0;

        static void fibre_func() nothrow
        {
            auto this_fibre = cast(Fibre*)co_data();
            while (true)
            {
                if (this_fibre.is_delegate)
                {
                    FibreEntryDelegate dg;
                    dg.ptr = this_fibre.user_data;
                    dg.funcptr = cast(void function() nothrow @nogc)this_fibre.fibre_entry;
                    dg();
                }
                else
                    this_fibre.fibre_entry(this_fibre.user_data);

                this_fibre.finished = true;

                // fibre is finished; we'll just yield immediately anytime it is awakened...
                while (this_fibre.finished)
                    co_switch(main_fibre);

                // fibre was recycled...
            }
        }

        fibre = co_create(stack_size, &fibre_func, &this);
    }

    this(FibreEntryDelegate fibre_entry, YieldHandler yield_handler, size_t stack_size = default_stack_size)
    {
        this(cast(FibreEntryFunc)fibre_entry.funcptr, yield_handler, fibre_entry.ptr, stack_size);

        is_delegate = true;
    }

    this(FibreEntryFunc fibre_entry, YieldHandler yield_handler, void* user_data = null, size_t stack_size = default_stack_size)
    {
        this(stack_size);

        this.fibre_entry = fibre_entry;
        this.yield_handler = yield_handler;
        this.user_data = user_data;

        finished = false;
    }

    package bool valid() const
        => fibre !is null;

    ~this()
    {
        if (fibre is null)
            return;
        assert(co_active() != fibre, "Can't delete the current fibre!");

        if (!finished)
        {
            abort();
            assert(finished && aborted, "Fibre did not abort!");
        }

        version (FreeRTOS)
            assert(co_active() == co_get_fibre_data(fibre).owner, "Only the creating task may drive a fibre");
        co_delete(fibre);
    }

    void resume()
    {
        version (FreeRTOS)
            assert(co_active() == co_get_fibre_data(fibre).owner, "Only the creating task may drive a fibre");
        co_switch(fibre);
    }

    void abort()
    {
        assert(co_active() == main_fibre, "Can't abort the running fibre!");

        if (finished)
            return;

        // every yield in the fibre returns `aborted` from here on, so it falls out through its own error paths
        abort_requested = true;
        aborted = true;
        version (FreeRTOS)
            assert(co_active() == co_get_fibre_data(fibre).owner, "Only the creating task may drive a fibre");
        co_switch(fibre);
        abort_requested = false;

        assert(finished, "Fibre did not return in response to abort!");
    }

    void recycle(FibreEntryDelegate fibre_entry) pure
    {
        assert(is_finished(), "Can't recycle a fibre that hasn't finished yet!");

        this.fibre_entry = cast(FibreEntryFunc)fibre_entry.funcptr;
        user_data = fibre_entry.ptr;
        is_delegate = true;
        abort_requested = false;
        finished = false;
        aborted = false;
        abort_yields = 0;
    }

    void recycle(FibreEntryFunc fibre_entry, void* user_data = null) pure
    {
        assert(is_finished(), "Can't recycle a fibre that hasn't finished yet!");

        this.fibre_entry = fibre_entry;
        this.user_data = user_data;
        is_delegate = false;
        abort_requested = false;
        finished = false;
        aborted = false;
        abort_yields = 0;
    }

    void reset() pure
    {
        assert(is_finished(), "Can't restart a fibre that hasn't finished yet!");

        abort_requested = false;
        finished = false;
        aborted = false;
        abort_yields = 0;
    }

    bool is_finished() const pure
        => finished;

    bool was_aborted() const pure
        => aborted;

    // A foreign RTOS may delete a suspended task without unwinding its C stack.
    package(urt) void abandon()
    {
        assert(co_active() != fibre, "Can't abandon the current fibre!");
        finished = true;
    }

    size_t stack_size() const pure
    {
        assert(fibre, "Fibre not created!");
        auto fdata = co_get_fibre_data(fibre);
        return fdata.stack_size;
    }

    version (UseWindowsFibreAPI) {}
    else version (FreeRTOS) {}
    else
    package bool owns_stack_address(const void* address) const
    {
        auto base = cast(const(ubyte)*)fibre;
        auto p = cast(const(ubyte)*)address;
        return p >= base && p < base + stack_size();
    }

    void* user_data;

private:
    FibreEntryFunc fibre_entry;
    YieldHandler yield_handler;

    cothread_t fibre;
    bool is_delegate;
    bool abort_requested;
    bool finished;
    bool aborted;
    ushort abort_yields;
}


YieldResult yield(AwakenEvent ev = null)
{
    debug assert(is_in_fibre(), "Can't yield the main thread!");

    Fibre* this_fibre = &get_fibre();

    // once abort is pending we never suspend again; the fibre must unwind itself and return
    if (this_fibre.abort_requested)
    {
        assert(++this_fibre.abort_yields < abort_yield_limit, "Fibre is ignoring the abort request!");
        return YieldResult.aborted;
    }

    ResumeHandler resume = null;
    if (this_fibre.yield_handler)
        resume = this_fibre.yield_handler(*this_fibre, ev);

    co_switch(main_fibre);

    if (resume)
        resume();

    return this_fibre.abort_requested ? YieldResult.aborted : YieldResult.resumed;
}

YieldResult sleep(Duration dur)
{
    debug assert(is_in_fibre(), "Can't sleep from the main thread!");

    static class SleepEvent : AwakenEvent
    {
    nothrow @nogc:
        import urt.time;

        Timer timer;

        this() @disable;
        this(Duration dur)
        {
            timer = Timer(dur);
        }

        final override bool ready() const
            => timer.expired();
    }

    // record the timer somewhere...
    import urt.util : InPlace;
    auto ev = InPlace!SleepEvent(dur);

    return yield(ev);
}

bool aborting()
    => is_in_fibre() && get_fibre().abort_requested;

ref Fibre get_fibre()
{
    return *cast(Fibre*)co_data();
}

bool is_in_fibre()
{
    // before the first fibre is created main_fibre is null, and co_active() never is
    return main_fibre !is null && co_active() != main_fibre;
}


private:

// The fibre runs in another task, so each task needs its own return target.
version (FreeRTOS)
    package void* main_fibre;
else
    __gshared void* main_fibre = null;


unittest
{
    // no fibre has necessarily been created yet in a fresh process; is_in_fibre() must say so
    {
        void* saved = main_fibre;
        main_fibre = null;
        assert(!is_in_fibre());
        assert(!aborting());
        main_fibre = saved;
    }

    __gshared x = 0;
    __gshared cleaned_up = false;

    static void entry(void* user_data) nothrow @nogc
    {
        x = 1;
        if (yield() == YieldResult.aborted)
        {
            cleaned_up = true;
            return;
        }
        assert(x == 2);
        x = 3;
        yield();
    }

    static ResumeHandler yield_handler(ref Fibre yielding, AwakenEvent awaken_event) nothrow @nogc
    {
        x += 10;
        return null;
    }

    auto f = Fibre(&entry, &yield_handler);
    f.resume();
    assert(x == 11);
    x = 2;
    f.resume();
    assert(x == 13);
    f.resume();
    assert(f.is_finished);
    assert(!f.was_aborted);
    assert(!cleaned_up);

    f.reset();
    f.resume();
    assert(x == 11);
    f.abort();
    assert(f.is_finished);
    assert(f.was_aborted);
    assert(cleaned_up);

    // a fibre that yields again while unwinding never suspends; it runs straight out
    __gshared uint yields_after_abort = 0;

    static void stubborn(void* user_data) nothrow @nogc
    {
        yield();
        while (yields_after_abort < 4)
        {
            if (yield() == YieldResult.aborted)
                ++yields_after_abort;
        }
    }

    auto g = Fibre(&stubborn, &yield_handler);
    g.resume();
    g.abort();
    assert(g.is_finished && g.was_aborted);
    assert(yields_after_abort == 4);
}


// internal implementations inspired by libco
//-------------------------------------------
nothrow:

package alias cothread_t = void*;
package alias coentry_t = void function() nothrow @nogc;

version (UseWindowsFibreAPI)
    public import urt.driver.windows.fibre;
else version (FreeRTOS)
    public import urt.driver.freertos.fibre;
else
{
    align(16) struct co_fibre_data
    {
        void* user_data;
        uint stack_size;
        uint flags;
    }

    private inout(co_fibre_data)* co_get_fibre_data(inout cothread_t fibre) pure
        => cast(co_fibre_data*)fibre - 1;

    align(16) size_t[save_state_len] co_active_buffer;
    cothread_t co_active_handle = null;

    cothread_t co_active()
    {
        if(!co_active_handle)
            co_active_handle = &co_active_buffer;
        return co_active_handle;
    }

    void* co_data()
        => (cast(co_fibre_data*)co_active_handle - 1).user_data;

    cothread_t co_derive(void[] memory, coentry_t entry, void* data)
    {
        if(!co_active_handle)
            co_active_handle = &co_active_buffer;

        if (!memory.ptr)
            return null;

        co_fibre_data* fdata = cast(co_fibre_data*)memory.ptr;
        fdata.user_data = data;
        fdata.stack_size = cast(uint)(memory.length - co_fibre_data.sizeof);
        fdata.flags = 0;

        cothread_t handle = fdata + 1;
        co_init_stack(handle, memory.ptr + memory.length, entry);
        return handle;
    }

    cothread_t co_create(size_t stack_size, coentry_t entry, void* data)
    {
        if (stack_size < save_state_len * size_t.sizeof + 16 ||
            stack_size > uint.max - co_fibre_data.sizeof - guard_band || (stack_size & 15))
            return null;

        void[] memory = alloc(stack_size + co_fibre_data.sizeof + guard_band, max(co_fibre_data.alignof, 16), MemFlags.fast);
        if(!memory)
            return null;

        static if (guard_band > 0)
        {
            (cast(uint[])memory[0 .. guard_band/2])[] = 0x0DF0ADBA;
            (cast(uint[])memory[$-guard_band/2 .. $])[] = 0x0DF0ADBA;
            memory = memory[guard_band/2 .. $-guard_band/2];
        }

        cothread_t co = co_derive(memory, entry, data);
        co_fibre_data* fdata = cast(co_fibre_data*)co - 1;
        fdata.flags = 1;
        return co;
    }

    void co_delete(cothread_t handle)
    {
        co_fibre_data* fdata = cast(co_fibre_data*)handle - 1;
        if (fdata.flags & 1)
        {
            void[] memory = (cast(void*)fdata)[0 .. co_fibre_data.sizeof + fdata.stack_size];
            static if (guard_band > 0)
                memory = (memory.ptr - guard_band/2)[0 .. memory.length + guard_band];
            free(memory);
        }
    }

    void co_switch(cothread_t handle)
    {
        cothread_t co_previous_handle = co_active_handle;
        co_active_handle = handle;
        co_swap(co_active_handle, co_previous_handle);
    }


    private import urt.driver.fibre : co_init_stack, co_swap, save_state_len;
}

unittest
{
    __gshared cothread_t main;
    __gshared uint x = 0;

    static void fibre()
    {
        x = cast(uint)cast(size_t)co_data();
        co_switch(main);
        assert(x == 2);
        x = 3;
        co_switch(main);
    }

    main = co_active();
    cothread_t fib = co_create(16*1024, &fibre, cast(void*)1);
    co_switch(fib);
    assert(x == 1);
    x = 2;
    co_switch(fib);
    assert(x == 3);
    co_delete(fib);
}
