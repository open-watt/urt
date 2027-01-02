module urt.driver.qualcomm.qgic2;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum bool has_per_irq_control = true;
enum bool has_irq_priority = true;
enum bool has_wait_for_interrupt = true;
enum bool has_global_irq_state = true;
enum bool has_smp = false;
enum uint irq_max = 512;

extern(C) void irq_init()
{
    write(gicc + control, 0);
    write(gicd + control, 0);
    immutable count = implemented_lines();
    for (uint line = 0; line < count; line += 32)
    {
        // SGIs are always enabled. PPIs are banked to the boot CPU.
        immutable mask = line ? uint.max : 0xffff_0000;
        write(gicd + clear_enable + line / 8, mask);
        write(gicd + clear_pending + line / 8, mask);
        write(gicd + clear_active + line / 8, mask);
    }
    // PPIs and SPIs without an explicit priority must start below the CPU mask.
    enum uint default_priority = 0xa0a0_a0a0;
    for (uint line = 16; line < count; line += 4)
        write(gicd + priorities + line, default_priority);
    auto target = cast(ubyte)read(gicd + targets);
    immutable uint target_word = target * 0x0101_0101u;
    for (uint line = 32; line < count; line += 4)
        write(gicd + targets + line, target_word);
    write(gicc + binary_point, 0);
    write(gicc + priority_mask, 0xf0);
    device_barrier();
    // As in Linux, use the non-secure aliases and leave group assignment to firmware.
    write(gicd + control, 1);
    write(gicc + control, 1);
    device_barrier();
}

bool irq_disable()
{
    size_t status;
    version (AArch64)
        asm nothrow @nogc { "mrs %0, daif; msr daifset, #2" : "=r"(status) :: "memory"; }
    else
        asm nothrow @nogc { "mrs %0, cpsr; cpsid i" : "=r"(status) :: "memory"; }
    return (status & irq_mask) == 0;
}

bool irq_enable()
{
    size_t status;
    version (AArch64)
        asm nothrow @nogc { "mrs %0, daif; msr daifclr, #2" : "=r"(status) :: "memory"; }
    else
        asm nothrow @nogc { "mrs %0, cpsr; cpsie i" : "=r"(status) :: "memory"; }
    return (status & irq_mask) == 0;
}

bool irq_set_enable(uint irq) => change_enable!true(irq);
bool irq_clear_enable(uint irq) => change_enable!false(irq);

void irq_set_priority(uint irq, ubyte priority)
{
    if (irq >= implemented_lines())
        return;
    volatileStore(cast(ubyte*)(gicd + priorities + irq), priority > 0xe0 ? 0xe0 : priority);
}

// For sources that only pulse. The line must be off.
void irq_set_edge(uint irq)
{
    if (irq < 32 || irq >= implemented_lines())
        return;
    immutable reg = gicd + configuration + irq / 16 * 4;
    write(reg, read(reg) | 2u << irq % 16 * 2);
    device_barrier();
}

void wait_for_interrupt()
{
    asm nothrow @nogc { "dsb sy; wfi" ::: "memory"; }
}

extern(C) void qgic2_irq()
{
    import urt.driver.irq : irq_dispatch;

    immutable ticket = read(gicc + acknowledge);
    immutable line = ticket & 0x3ff;
    if (line >= 1020)
        return;
    irq_dispatch(line);
    device_barrier();
    write(gicc + end_interrupt, ticket);
}

private:

// The Linux ipq6018 and ipq4019 dtsi place the QGIC2 distributor and CPU interface at the same bases.
enum size_t gicd = 0x0b00_0000, gicc = 0x0b00_2000;
enum uint control = 0x00, typer = 0x04;
enum uint priority_mask = 0x04, binary_point = 0x08, acknowledge = 0x0c, end_interrupt = 0x10;
enum uint set_enable = 0x100, clear_enable = 0x180, clear_pending = 0x280, clear_active = 0x380;
enum uint priorities = 0x400, targets = 0x800, configuration = 0xc00;
enum size_t irq_mask = 1 << 7;

bool change_enable(bool enable)(uint irq)
{
    if (irq < 16 || irq >= implemented_lines())
        return false;
    immutable word = irq / 32 * 4;
    immutable bit = 1u << (irq % 32);
    immutable was_enabled = (read(gicd + set_enable + word) & bit) != 0;
    write(gicd + (enable ? set_enable : clear_enable) + word, bit);
    device_barrier();
    return was_enabled;
}

uint implemented_lines()
{
    immutable lines = ((read(gicd + typer) & 31) + 1) * 32;
    return lines < irq_max ? lines : irq_max;
}

uint read(size_t address) => volatileLoad(cast(uint*)address);

void write(size_t address, uint value)
{
    volatileStore(cast(uint*)address, value);
}

void device_barrier()
{
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}
