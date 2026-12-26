module urt.driver.cortex_m.fibre_irq;

version (CortexMPreemptibleWorker):

import core.volatile;

import urt.compiler : naked;
import urt.driver.preempt_worker : active_worker;
import urt.fibre : Fibre, yield;
import urt.processor : ProcFeatures;

nothrow @nogc:

static assert(ProcFeatures.thumb2, "The Cortex-M worker needs Thumb-2");

package(urt.driver):

void enable_worker_switch()
{
    volatileStore(shpr3, volatileLoad(shpr3) | 0x00FF_0000);
}

bool can_park_worker(ref const Fibre fibre)
{
    // A timer IRQ can preempt PendSV or fire before co_swap has changed MSP.
    uint stack_marker;
    return (volatileLoad(icsr) & return_to_base) != 0 && cortex_m_worker_restore_frame is null
        && fibre.owns_stack_address(&stack_marker);
}

void pend_worker_switch()
{
    volatileStore(icsr, pend_pendsv_set);
}

private:
enum icsr = cast(uint*)0xE000_ED04;
enum shpr3 = cast(uint*)0xE000_ED20;
enum return_to_base = 1U << 11;
enum pend_pendsv_set = 1U << 28;

extern(C) __gshared void* cortex_m_worker_restore_frame;

extern(C) void cortex_m_worker_park(void* frame)
{
    yield();
    // can_park_worker refuses while a restore frame is pending, which stands in for masking IRQs.
    cortex_m_worker_restore_frame = frame;
    active_worker.unparked();
    pend_worker_switch();
    // PendSV restores the original interrupted instruction, bypassing this frame.
    for (;;)
    {
        asm nothrow @nogc
        {
            "isb";
        }
    }
}

pragma(mangle, "PendSV_Handler")
pragma(inline, false)
extern(C) void pendsv_handler() @naked
{
    // On expiry, return to a Thread-mode trampoline on the worker stack.
    // A second PendSV restores the original frame after the owner resumes it.
    version (ARM_HardFloat)
        enum save_floats = "vpush {d8-d15}", restore_floats = "vpop {d8-d15}";
    else
        enum save_floats = "", restore_floats = "";
    asm nothrow @nogc
    {
        (`
        ldr r1, =cortex_m_worker_restore_frame
        ldr r0, [r1]
        cbnz r0, 1f

        push {r3-r11, lr}
        ` ~ save_floats ~ `
        mov r0, sp
        sub sp, #32
        str r0, [sp]
        ldr r0, =cortex_m_worker_park
        bic r0, r0, #1
        str r0, [sp, #24]
        mov r0, #0x01000000
        str r0, [sp, #28]
        mvn lr, #6
        bx lr

    1:
        movs r2, #0
        str r2, [r1]
        mov sp, r0
        ` ~ restore_floats ~ `
        pop {r3-r11, lr}
        bx lr
        `)
        :
        :
        : "r0", "r1", "r2", "sp", "lr", "memory";
    }
}
