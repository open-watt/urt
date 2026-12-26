// CH32V307 interrupt controller: the QingKe PFIC, 104 vectors of which 0-15 are the core's own.
module urt.driver.ch32.irq;

import core.volatile;

public import urt.driver.riscv.csr : irq_disable, irq_enable;

@nogc nothrow:

enum bool has_per_irq_control    = true;
enum bool has_irq_priority       = true;
enum bool has_wait_for_interrupt = true;
enum bool has_global_irq_state   = true;
enum bool has_smp                = false;
enum uint irq_max = 104;

enum uint systick_irq = 12;

extern(C) void irq_init()
{
    foreach (uint i; 0 .. irq_words)
    {
        volatileStore(reg(pfic_irer + i * 4), ~0u);
        volatileStore(reg(pfic_iprr + i * 4), ~0u);
    }

    // A pending interrupt does not end wfi while mstatus.MIE is clear, which is how irq_wait sleeps.
    volatileStore(reg(pfic_sctlr), volatileLoad(reg(pfic_sctlr)) | sctlr_wfi_to_wfe | sctlr_sev_on_pend);
}

// Sleep stops the DMA controllers too, so with either clocked the wait stays awake and watches for a pending interrupt.
void wait_for_interrupt()
{
    import urt.driver.ch32 : rcc_ahbpcenr, rcc_base;
    import urt.driver.riscv.csr : wfi = wait_for_interrupt;

    enum uint dma_clocks = 3;
    if (!(volatileLoad(cast(uint*)(rcc_base + rcc_ahbpcenr)) & dma_clocks))
        return wfi();
    while (true)
    {
        foreach (uint i; 0 .. irq_words)
        {
            if (volatileLoad(reg(pfic_ipr + i * 4)) & volatileLoad(reg(pfic_isr + i * 4)))
                return;
        }
    }
}

extern(C) noreturn pfic_system_reset()
{
    volatileStore(reg(pfic_cfgr), key3 | cfgr_sysreset);
    for (;;)
    {}
}


package(urt.driver):

bool irq_set_enable(uint irq)
{
    immutable prev = enabled(irq);
    volatileStore(reg(pfic_ienr + irq / 32 * 4), 1u << irq % 32);
    return prev;
}

bool irq_clear_enable(uint irq)
{
    immutable prev = enabled(irq);
    volatileStore(reg(pfic_irer + irq / 32 * 4), 1u << irq % 32);
    return prev;
}

void irq_set_pending(uint irq)
{
    volatileStore(reg(pfic_ipsr + irq / 32 * 4), 1u << irq % 32);
}

void irq_clear_pending(uint irq)
{
    volatileStore(reg(pfic_iprr + irq / 32 * 4), 1u << irq % 32);
}

// Lower is more urgent, as in the facade; the PFIC implements only the top bits.
void irq_set_priority(uint irq, ubyte priority)
{
    volatileStore(cast(ubyte*)(pfic_base + pfic_iprior + irq), priority);
}

extern(C) void _irq_dispatch(uint irq)
{
    import urt.driver.irq : irq_dispatch;
    irq_dispatch(irq);
}


private:

enum size_t pfic_base   = 0xE000_E000;
enum uint   pfic_isr    = 0x000;
enum uint   pfic_ipr    = 0x020;
enum uint   pfic_cfgr   = 0x048;
enum uint   pfic_ienr   = 0x100;
enum uint   pfic_irer   = 0x180;
enum uint   pfic_ipsr   = 0x200;
enum uint   pfic_iprr   = 0x280;
enum uint   pfic_iprior = 0x400;
enum uint   pfic_sctlr  = 0xD10;

enum uint key3          = 0xBEEF_0000;
enum uint cfgr_sysreset = 1 << 7;

enum uint sctlr_wfi_to_wfe  = 1 << 3;
enum uint sctlr_sev_on_pend = 1 << 4;

enum uint irq_words = (irq_max + 31) / 32;

uint* reg(uint offset)
    => cast(uint*)(pfic_base + offset);

bool enabled(uint irq)
    => (volatileLoad(reg(pfic_isr + irq / 32 * 4)) & (1u << irq % 32)) != 0;
