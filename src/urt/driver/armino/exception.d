// Stack traces through libgcc's EHABI unwinder; no on-device symbols, decode with arm-none-eabi-addr2line.
module urt.driver.armino.exception;

import urt.attribute : noinline;
import urt.internal.exception : Resolved;

nothrow @nogc:

@noinline
size_t _capture_trace(void*[] addrs) @trusted
{
    if (addrs.length == 0)
        return 0;

    struct State
    {
        void*[] out_addrs;
        size_t count;
        ubyte skip;
    }

    extern(C) static int callback(void* ctx, void* data) nothrow @nogc
    {
        auto s = cast(State*) data;
        if (s.skip > 0)
        {
            --s.skip;
            return 0;
        }
        if (s.count >= s.out_addrs.length)
            return 1;
        auto ip = _Unwind_GetIP(ctx);
        if (!ip)
            return 1;
        s.out_addrs[s.count++] = cast(void*) ip;
        return 0;
    }

    // Skip _capture_trace itself and the public wrapper.
    State state = State(addrs, 0, 2);
    _Unwind_Backtrace(&callback, &state);
    return state.count;
}

pragma(inline, false)
void* _caller_address(uint skip) @trusted
{
    void*[32] buf = void;
    const n = _capture_trace(buf[]);
    const want = skip + 2;
    if (n <= want)
        return null;
    return buf[want];
}

bool _resolve_address(void* addr, out Resolved r) @trusted
{
    return false;
}

bool _resolve_batch(const(void*)[], Resolved[]) @trusted
{
    return false;
}


private:

alias _Unwind_Trace_Fn = extern(C) int function(void* ctx, void* data) nothrow @nogc;
extern(C) int _Unwind_Backtrace(_Unwind_Trace_Fn, void*);

// On ARM EHABI _Unwind_GetIP is a macro over _Unwind_VRS_Get; the Thumb bit comes off the pc.
size_t _Unwind_GetIP(void* ctx) @trusted
{
    enum _UVRSC_CORE = 0, _UVRSD_UINT32 = 0, pc_reg = 15;
    uint pc;
    _Unwind_VRS_Get(ctx, _UVRSC_CORE, pc_reg, _UVRSD_UINT32, &pc);
    return pc & ~1u;
}

extern(C) int _Unwind_VRS_Get(void* ctx, int regclass, uint regno, int representation, void* valuep);
