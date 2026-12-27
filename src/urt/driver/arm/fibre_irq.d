module urt.driver.arm.fibre_irq;

version (Beken):
version (BareMetal):

import ldc.attributes : target;

import urt.compiler : naked;
import urt.driver.preempt_worker : active_worker;
import urt.fibre : yield;

nothrow @nogc:

// The IRQ wrapper has saved r0-r3, r12 and the adjusted return PC.
// r4-r11 survive the dispatcher and are preserved by the fibre switch.
@target("no-thumb-mode")
pragma(inline, false)
extern(C) void arm_worker_irq_tail() @naked
{
    asm nothrow @nogc
    {
        `
        mrs r1, spsr
        and r0, r1, #31
        cmp r0, #0x13
        bne 1f

        mrs r2, cpsr
        msr cpsr_c, #0xd3
        mov r0, sp
        msr cpsr_c, r2
        bl arm_worker_should_park
        cmp r0, #0
        beq 1f

        mrs r1, spsr
        mov r0, sp
        add sp, sp, #24
        msr cpsr_c, #0xd3

        mov r2, sp
        sub sp, sp, #40
        bic sp, sp, #7
        str r1, [sp, #32]
        str r2, [sp, #20]
        str lr, [sp, #24]
        mov r12, r0
        ldmia r12!, {r0-r3}
        stmia sp, {r0-r3}
        ldmia r12, {r0-r1}
        str r0, [sp, #16]
        str r1, [sp, #28]

        ldr r1, [sp, #32]
        bic r1, r1, #0x20
        msr cpsr_c, #0xd2
        msr spsr_cxsf, r1
        adr lr, 2f
        movs pc, lr

    2:
        bl arm_worker_yield
        msr cpsr_c, #0xd3
        bl arm_worker_unparked

        ldr r0, [sp, #32]
        msr spsr_cxsf, r0
        ldmia sp, {r0-r3, r12, sp, lr, pc}^

    1:
        ldmia sp!, {r0-r3, r12, pc}^
        `
        :
        :
        : "r0", "r1", "r2", "r3", "r12", "sp", "lr", "memory";
    }
}

extern(C) void arm_worker_yield()
{
    yield();
}

extern(C) void arm_worker_unparked()
{
    active_worker.unparked();
}
