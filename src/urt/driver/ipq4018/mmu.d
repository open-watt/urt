module urt.driver.ipq4018.mmu;

nothrow @nogc:

extern(C) extern __gshared uint[4096] __l1;
extern(C) extern immutable ubyte _irq_stack_top;

// One first-level section per MiB.
extern(C) void ipq4018_map_runtime()
{
    enum uint ddr = 0x8000_0000;
    enum uint sectionRW = 2 | (1 << 10) | (1 << 16);
    enum uint normal = sectionRW | (1 << 12);
    enum uint device = sectionRW | (1 << 2) | (1 << 4);
    foreach (i, ref entry; __l1)
    {
        const base = cast(uint)i << 20;
        if (base < ddr)
            entry = base | device;
        else if (base < cast(uint)&_irq_stack_top)
            entry = base | normal | 0xc;
        else
            entry = 0;
    }
    ipq4018_enable_translation(__l1.ptr);
}

private extern(C) void ipq4018_enable_translation(uint* table);
