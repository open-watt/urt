module urt.driver.xtensa.fibre;

import urt.compiler;
import urt.fibre : coentry_t, cothread_t;
import urt.util : is_aligned;

nothrow @nogc:

// Xtensa call0 ABI: callee-saved a0 (return addr), a1 (sp), a12-a15
// TODO: if windowed ABI is used, need register window spill (entry/retw)
enum save_state_len = 6;

void co_init_stack(void* base, void* top, coentry_t entry)
{
    assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

    void** p = cast(void**)base;
    p[0] = cast(void*)top;  // starting a1 (sp)
    p[1] = entry;           // starting a0 (return address)
}

pragma(inline, false)
extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
{
    asm nothrow @nogc
    {
        `
        s32i a1,  a3, 0
        s32i a0,  a3, 4
        s32i a12, a3, 8
        s32i a13, a3, 12
        s32i a14, a3, 16
        s32i a15, a3, 20
        l32i a1,  a2, 0
        l32i a12, a2, 8
        l32i a13, a2, 12
        l32i a14, a2, 16
        l32i a15, a2, 20
        l32i a0,  a2, 4
        ret
        `
        : // no outputs
        : // a2=new_ctx, a3=old_ctx (@naked, call0 ABI)
        : "memory";
    }
}
