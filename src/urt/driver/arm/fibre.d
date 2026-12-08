module urt.driver.arm.fibre;

import urt.compiler : naked;
import urt.fibre : coentry_t, cothread_t;
import urt.processor : ProcFeatures;
import urt.util : is_aligned;

nothrow @nogc:

// The hard-float ABI also preserves d8-d15.
version (ARM_HardFloat)
    enum save_state_len = 26;
else
    enum save_state_len = 10;

void co_init_stack(void* base, void* top, coentry_t entry)
{
    assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

    void** p = cast(void**)base;
    p[8] = cast(void*)top;  // starting sp
    p[9] = entry;           // starting lr
}

pragma(inline, false)
extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
{
    version (ARM_HardFloat)
    {
        asm nothrow @nogc
        {
            `
            add r2, r1, #40
            vstmia r2, {d8-d15}
            add r2, r0, #40
            vldmia r2, {d8-d15}
            `
            :
            :
            : "r2", "memory";
        }
    }
    // thumb-mode: compiler is generating Thumb instructions (Cortex-M micros)
    // thumb2: ISA supports Thumb-2 (true for both Cortex-M4+ and Cortex-A7+)
    // We check thumb (active mode), not thumb2 (capability), to avoid
    // using the Thumb path on full ARM cores that can use stmia with sp.
    static if (ProcFeatures.thumb && !ProcFeatures.thumb2)
    {
        // Thumb-1 load/store multiple only accepts low registers.
        asm nothrow @nogc
        {
            `
            stmia r1!, {r4-r7}
            mov r2, r8
            mov r3, r9
            mov r4, r10
            mov r5, r11
            mov r6, sp
            mov r7, lr
            stmia r1!, {r2-r7}
            adds r1, r0, #0
            adds r1, #16
            ldmia r1!, {r2-r6}
            mov r8, r2
            mov r9, r3
            mov r10, r4
            mov r11, r5
            mov sp, r6
            ldmia r0!, {r4-r7}
            ldr r2, [r1]
            bx r2
            `
            : // no outputs
            : // "r"(new_ctx), "r"(old_ctx) // function is @naked, so the ABI takes care of this
            : "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "sp", "lr", "memory";
        }
    }
    else static if (ProcFeatures.thumb)
    {
        // Thumb mode (Cortex-M): SP cannot appear in stm/ldm register lists.
        // Layout: [r4..r11](0-28), [sp](32), [lr/pc](36) - matches co_init_stack
        asm nothrow @nogc
        {
            `
            stmia r1!, {r4-r11}
            mov r2, sp
            str r2, [r1]
            str lr, [r1, #4]
            ldmia r0!, {r4-r11}
            ldr r2, [r0]
            ldr r3, [r0, #4]
            mov sp, r2
            bx r3
            `
            : // no outputs
            : // "r"(new_ctx), "r"(old_ctx) // function is @naked, so the ABI takes care of this
            : "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "sp", "lr", "memory";
        }
    }
    else
    {
        // ARM mode: SP can appear in stm/ldm
        asm nothrow @nogc
        {
            `
            stmia r1!, {r4-r11,sp,lr}
            ldmia r0!, {r4-r11,sp,pc}
            `
            : // no outputs
            : // "r"(new_ctx), "r"(old_ctx) // function is @naked, so the ABI takes care of this
            : "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "sp", "lr", "memory";
        }
    }
}
