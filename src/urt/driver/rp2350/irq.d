// RP-series peripheral interrupts through the Cortex-M NVIC.
module urt.driver.rp2350.irq;

public import urt.driver.cortex_m.nvic;

@nogc nothrow:

enum bool has_per_irq_control = true;
enum bool has_irq_priority = true;
enum bool has_wait_for_interrupt = true;
enum bool has_global_irq_state = true;
enum bool has_smp = false;
version (RP2040)
{
    enum uint irq_max = 32;
    enum uint[2] test_irq_lines = [26, 27];
}
else
{
    enum uint irq_max = 52;

    // SPAREIRQ_IRQ_0 and _1: no peripheral drives them.
    enum uint[2] test_irq_lines = [46, 47];
}
