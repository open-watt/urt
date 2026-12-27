module urt.driver.bk7231.radio_irq;

version (BK7238Radio):

import ldc.attributes : target;
import urt.driver.irq : irq_handler_set, irq_line_enable, irq_line_disable, irq_critical;

@nogc nothrow:

// arch.h saves the two bits independently. A nonzero result means the
// caller must leave this class masked when it exits the critical section.
extern(C) uint portDISABLE_IRQ() => mask_irq!0x80();
extern(C) uint portDISABLE_FIQ() => mask_irq!0x40();
extern(C) void portENABLE_IRQ() { unmask_irq!0x80(); }
extern(C) void portENABLE_FIQ() { unmask_irq!0x40(); }

@target("no-thumb-mode")
pragma(inline, false)
extern(C) uint platform_is_in_interrupt_context()
{
    uint cpsr;
    asm @nogc nothrow { "mrs %0, cpsr" : "=r" (cpsr); }
    immutable mode = cpsr & 31;
    return mode == 0x11 || mode == 0x12;
}

extern(C) void intc_service_register(ubyte line, ubyte priority, Handler handler)
{
    // Only SARADC and radio FIQs belong to the SDK. In particular the
    // console owns the general DMA IRQ even when Wi-Fi is running.
    if ((line != 11 && line < 16) || line >= handlers.length || !handler)
        return;
    const fiq = portDISABLE_FIQ();
    const irq = portDISABLE_IRQ();
    scope (exit)
    {
        if (!fiq)
            portENABLE_FIQ();
        if (!irq)
            portENABLE_IRQ();
    }
    if (handlers[line])
        return;
    auto previous = irq_handler_set(line, &dispatch);
    if (previous)
    {
        irq_handler_set(line, previous);
        return;
    }
    handlers[line] = handler;
    priorities[line] = priority;
    // The vendor intc_init normally unmasks the modem and MAC together.
    // Enable each line only once its handler has been published.
    if (line >= 16 && line <= 22)
        irq_line_enable(line);
}

extern(C) void intc_spurious()
{
    assert(0, "Unexpected radio interrupt");
}

// These two lines use native handlers instead of intc_service_register.
// Preserve the SDK's order relative to MAC events (intc_pub.h).
version (BK7238Ble)
    package void controller_priorities()
    {
        priorities[29] = 13;
        priorities[30] = 8;
    }

// Smaller priority numbers go first when multiple MAC events are pending.
package uint first_fiq(uint pending)
{
    import core.bitop : bsf;

    uint first = bsf(pending);
    for (pending &= pending - 1; pending; pending &= pending - 1)
    {
        uint next = bsf(pending);
        if (priorities[next] < priorities[first])
            first = next;
    }
    return first;
}

private:

enum adc = 11;
__gshared bool polling_adc;

// saradc_open enables IRQ11 itself. During synchronous RF calibration
// the library polls the FIFO, so the ISR must leave its samples alone.
// saradc_close disables the source. Subsequent temperature conversions
// enable it again and use the ordinary interrupt handler.
package void calibration_polling(bool active)
{
    auto guard = irq_critical();
    irq_line_disable(adc);
    polling_adc = active;
}

alias Handler = extern(C) void function() nothrow @nogc;
__gshared Handler[32] handlers;
__gshared ubyte[32] priorities;

void dispatch(uint line)
{
    if (line == adc && polling_adc)
    {
        auto guard = irq_critical();
        irq_line_disable(line);
        return;
    }
    handlers[line]();
}

@target("no-thumb-mode")
pragma(inline, false)
uint mask_irq(uint bit)()
{
    uint cpsr;
    asm @nogc nothrow { "mrs %0, cpsr" : "=r" (cpsr) : : "memory"; }
    asm @nogc nothrow { "msr cpsr_c, %0" :: "r" (cpsr | bit) : "memory"; }
    return cpsr & bit;
}

@target("no-thumb-mode")
pragma(inline, false)
void unmask_irq(uint bit)()
{
    uint cpsr;
    asm @nogc nothrow { "mrs %0, cpsr" : "=r" (cpsr) : : "memory"; }
    asm @nogc nothrow { "msr cpsr_c, %0" :: "r" (cpsr & ~bit) : "memory"; }
}
