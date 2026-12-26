// The QingKe SysTick: a 64-bit up-counter at HCLK/8 with a 64-bit compare.
module urt.driver.ch32.timer;

import urt.driver.ch32 : clock_enable, hclk_hz, rcc_apb1pcenr;
import urt.driver.ch32.irq : systick_irq;
import urt.driver.irq : IrqHandler, irq_critical, irq_handler_set, irq_line_enable, irq_line_pend;
import urt.driver.riscv.clint : mtimecmp_write;

import core.volatile;

@nogc nothrow:

enum uint mtime_freq_hz = hclk_hz / 8;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = true;

void mtime_init()
{
    volatileStore(reg(stk_ctlr), 0);
    mtimecmp_write(stk_base + stk_cmplr, ulong.max);
    volatileStore(reg(stk_sr), 0);
    volatileStore(reg(stk_ctlr), ctlr_ste | ctlr_stie | ctlr_init);
    irq_handler_set(systick_irq, &systick_isr);
    irq_line_enable(systick_irq);
}

ulong mtime_read()
{
    uint hi = void, lo = void;
    do
    {
        hi = volatileLoad(reg(stk_cnth));
        lo = volatileLoad(reg(stk_cntl));
    }
    while (hi != volatileLoad(reg(stk_cnth)));
    return (ulong(hi) << 32) | lo;
}

version (StockFreeRTOS)
{
    import urt.driver.freertos.compare : KernelCompare;
    mixin KernelCompare!(mtime_freq_hz, mtime_read, program_compare);
}
else
{
    void timer_compare_arm(ulong deadline)
    {
        auto guard = irq_critical();
        _deadline = deadline;
        program_compare(deadline);
    }
}

// Equality triggers the compare. Pend it explicitly if programming ran late.
private void program_compare(ulong deadline)
{
    mtimecmp_write(stk_base + stk_cmplr, deadline);
    if (deadline != ulong.max && mtime_read() >= deadline)
        irq_line_pend(systick_irq);
}

// TIM7 as a one-shot interrupt: it fires at an mtime deadline, or early where that is past its 65 ms reach.
void oneshot_init(IrqHandler handler)
{
    clock_enable(rcc_apb1pcenr, 5);
    tim7(tim_psc) = hclk_hz / 1_000_000 - 1;
    tim7(tim_swevgr) = 1;
    tim7(tim_intfr) = 0;
    tim7(tim_dmaintenr) = 1;
    irq_handler_set(tim7_irq, handler);
    irq_line_enable(tim7_irq);
}

void oneshot_start(ulong deadline)
{
    immutable ulong now = mtime_read();
    immutable ulong ticks = deadline > now ? deadline - now : 0;
    immutable uint us = ticks < 60_000 * mtime_mhz ? cast(uint)ticks / mtime_mhz + 1 : 60_000;
    tim7(tim_ctlr1) = 0;
    tim7(tim_atrlr) = cast(ushort)us;
    tim7(tim_cnt) = 0;
    tim7(tim_ctlr1) = 1 | 1 << 2 | 1 << 3;          // enabled, one pulse, interrupting on overflow alone
}

void oneshot_ack()
{
    tim7(tim_intfr) = 0;
}


private:

enum uint mtime_mhz = mtime_freq_hz / 1_000_000;

enum uint tim7_irq = 71;
enum uint tim_ctlr1 = 0x00, tim_dmaintenr = 0x0C, tim_intfr = 0x10, tim_swevgr = 0x14, tim_cnt = 0x24, tim_psc = 0x28, tim_atrlr = 0x2C;

struct Reg16
{
    ushort* reg;
nothrow @nogc:
    void opAssign(ushort value)
    {
        volatileStore(reg, value);
    }
}

Reg16 tim7(uint offset)
    => Reg16(cast(ushort*)(0x4000_1400 + offset));

enum size_t stk_base  = 0xE000_F000;
enum uint   stk_ctlr  = 0x00;
enum uint   stk_sr    = 0x04;
enum uint   stk_cntl  = 0x08;
enum uint   stk_cnth  = 0x0C;
enum uint   stk_cmplr = 0x10;

enum uint ctlr_ste  = 1 << 0;
enum uint ctlr_stie = 1 << 1;
enum uint ctlr_init = 1 << 5;

__gshared ulong _deadline = ulong.max;

uint* reg(uint offset)
    => cast(uint*)(stk_base + offset);

void systick_isr(uint)
{
    import urt.driver.timer : timer_compare_fired;

    volatileStore(reg(stk_sr), 0);
    version (StockFreeRTOS)
        kernel_compare_fired();
    else if (mtime_read() >= _deadline)
        timer_compare_fired();
    else
        timer_compare_arm(_deadline);
}
