// BK7231 timer driver (shared by BK7231N and BK7231T)
//
// The BK7231 timer/PWM block lives at PWM_NEW_BASE = 0x0080_2A00.
// Timers 0-2 run from 26MHz, timers 3-5 from 32kHz.
//
// We use Timer0 as a freerunning monotonic clock source at 26MHz.
// The counter counts up from 0 to the period register value, then wraps.
// With period = 0xFFFF_FFFF, it wraps every ~165s at 26MHz.
//
// Reading the current count is a two-step process:
//   1. Write (timer_index << 2) | 1 to READ_CTL
//   2. Poll READ_CTL until bit 0 clears
//   3. Read current count from READ_VALUE
//
// Register layout verified against Beken SDK:
//   sdk/OpenBK7231N/platforms/bk7231n/bk7231n_os/beken378/driver/pwm/bk_timer.h
//   sdk/OpenBK7231N/platforms/bk7231n/bk7231n_os/beken378/driver/pwm/bk_timer.c
module urt.driver.bk7231.timer;

import core.volatile;

import urt.driver.irq : IrqHandler, irq_handler_set, irq_line_enable;

@nogc nothrow:


// --- Timer/PWM base (from SDK pwm.h) --------------------------------

private enum uint PWM_NEW_BASE = 0x0080_2A00;


// --- Timer0-2 registers (26MHz group) --------------------------------

private enum : uint
{
    // Period/end-value registers (one per timer, writable)
    TIMER0_PERIOD = PWM_NEW_BASE + 0 * 4,  // 0x0080_2A00
    TIMER1_PERIOD = PWM_NEW_BASE + 1 * 4,  // 0x0080_2A04
    TIMER2_PERIOD = PWM_NEW_BASE + 2 * 4,  // 0x0080_2A08

    // Shared control register for Timer0-2
    TIMER0_2_CTL  = PWM_NEW_BASE + 3 * 4,  // 0x0080_2A0C

    // Counter read-back registers (BK7231N/U; BK7231T has them in practice)
    TIMER0_2_READ_CTL   = PWM_NEW_BASE + 4 * 4,  // 0x0080_2A10
    TIMER0_2_READ_VALUE = PWM_NEW_BASE + 5 * 4,  // 0x0080_2A14

    TIMER3_PERIOD = PWM_NEW_BASE + 0x10 * 4,
    TIMER3_5_CTL  = PWM_NEW_BASE + 0x13 * 4,
}


// --- Timer0-2 control register bits ----------------------------------

private enum : uint
{
    TIMER0_EN     = 1 << 0,
    TIMER1_EN     = 1 << 1,
    TIMER2_EN     = 1 << 2,
    CLK_DIV_POS   = 3,         // 3-bit divider: actual_div = reg_val + 1
    CLK_DIV_MASK  = 0x7 << 3,
    TIMER0_INT    = 1 << 7,    // Timer0 interrupt flag (write 1 to clear)
    TIMER1_INT    = 1 << 8,
    TIMER2_INT    = 1 << 9,
    INT_FLAG_MASK = 0x7 << 7,
}


// --- ICU clock power for timers --------------------------------------
// From SDK icu.h: ICU_PERI_CLK_PWD = ICU_BASE + 2*4 = 0x0080_2008

private enum uint ICU_PERI_CLK_PWD    = 0x0080_2008;
private enum uint PWD_TIMER_26M_CLK   = 1 << 20;
private enum uint PWD_TIMER_32K_CLK   = 1 << 21;


// --- Public interface ------------------------------------------------

enum uint mtime_freq_hz = 26_000_000;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = false;

private __gshared uint timer_high;
private __gshared uint timer_last;

void timer_hw_init()
{
    // Enable 26MHz timer clock (clear power-down bit)
    uint pwd = volatileLoad(cast(uint*)(cast(size_t)ICU_PERI_CLK_PWD));
    pwd &= ~PWD_TIMER_26M_CLK;
    volatileStore(cast(uint*)(cast(size_t)ICU_PERI_CLK_PWD), pwd);

    // Set Timer0 period to maximum (freerunning)
    volatileStore(cast(uint*)(cast(size_t)TIMER0_PERIOD), 0xFFFF_FFFF);

    // Configure control: enable Timer0, div=1 (CLK_DIV=0), clear interrupt flags
    uint ctl = volatileLoad(cast(uint*)(cast(size_t)TIMER0_2_CTL));
    ctl &= ~(CLK_DIV_MASK | INT_FLAG_MASK);  // div=0 means /1, clear int flags
    ctl |= TIMER0_EN;
    volatileStore(cast(uint*)(cast(size_t)TIMER0_2_CTL), ctl);

    timer_high = 0;
    timer_last = 0;
}

// Read the current Timer0 count via the READ_CTL/READ_VALUE mechanism.
// Hardware clears READ_CTL bit 0 when the snapshot is ready.
private uint timer0_read_count()
{
    enum uint read_ctl_addr  = TIMER0_2_READ_CTL;
    enum uint read_val_addr  = TIMER0_2_READ_VALUE;

    // Trigger read for timer index 0: (index << 2) | 1
    volatileStore(cast(uint*)(cast(size_t)read_ctl_addr), (0 << 2) | 1);

    // Poll until hardware clears bit 0 (should be near-instant at 26MHz)
    while (volatileLoad(cast(uint*)(cast(size_t)read_ctl_addr)) & 1)
    {}

    return volatileLoad(cast(uint*)(cast(size_t)read_val_addr));
}

// Read monotonic 64-bit tick count.
// Must be called at least once per ~165 seconds (2^32 / 26MHz) to catch
// rollovers. The main loop at 20Hz guarantees this.
ulong mtime_read()
{
    uint now = timer0_read_count();
    if (now < timer_last)
        ++timer_high;
    timer_last = now;
    return (cast(ulong)timer_high << 32) | now;
}

alias TimerCallback = void function() @nogc nothrow;

private __gshared TimerCallback tick_callback;

void timer_set_periodic(ulong period_ticks, TimerCallback cb)
{
    tick_callback = cb;

    uint ctl = reg_read(TIMER0_2_CTL);

    if (!cb || period_ticks == 0)
    {
        reg_write(TIMER0_2_CTL, ctl & ~(INT_FLAG_MASK | TIMER1_EN));
        return;
    }

    assert(period_ticks <= uint.max, "bk7231 timer: period out of range");
    reg_write(TIMER1_PERIOD, cast(uint)period_ticks);

    install_isr();
    reg_write(TIMER0_2_CTL, (ctl & ~INT_FLAG_MASK) | TIMER1_EN);
}

private __gshared TimerCallback timer2_callback;

// Timer2 serves a driver's own deadlines: cb runs from interrupt context every period while set; null stops it.
void timer2_set_periodic(ulong period_ticks, TimerCallback cb)
{
    timer2_callback = cb;
    immutable uint ctl = reg_read(TIMER0_2_CTL) & ~INT_FLAG_MASK;
    if (!cb || period_ticks == 0)
    {
        reg_write(TIMER0_2_CTL, ctl & ~TIMER2_EN);
        return;
    }
    assert(period_ticks <= uint.max, "bk7231 timer: period out of range");
    reg_write(TIMER2_PERIOD, cast(uint)period_ticks);
    install_isr();
    reg_write(TIMER0_2_CTL, ctl | TIMER2_EN);
}

enum uint slow_timer_hz = 32_000;

alias SlowTimerCallback = void function(uint timer) @nogc nothrow;

private __gshared SlowTimerCallback[3] slow_callback;

void slow_timer_set_oneshot(uint timer, uint ticks, SlowTimerCallback cb)
{
    assert(timer < 3);
    immutable uint en = 1 << timer;
    reg_write(TIMER3_5_CTL, reg_read(TIMER3_5_CTL) & ~(INT_FLAG_MASK | en));
    clear_flags(TIMER3_5_CTL, TIMER0_INT << timer);
    slow_callback[timer] = cb;
    if (!cb)
        return;
    reg_write(ICU_PERI_CLK_PWD, reg_read(ICU_PERI_CLK_PWD) & ~PWD_TIMER_32K_CLK);
    reg_write(TIMER3_PERIOD + timer * 4, ticks);
    irq_handler_set(IRQ_TIMER, &slow_timer_isr);
    irq_line_enable(IRQ_TIMER);
    reg_write(TIMER3_5_CTL, (reg_read(TIMER3_5_CTL) & ~(INT_FLAG_MASK | CLK_DIV_MASK)) | en);
}

void timer_spin(uint ticks)
{
    immutable uint start = timer0_read_count();
    while (timer0_read_count() - start < ticks)
    {}
}

private void install_isr()
{
    if (IrqHandler prior = irq_handler_set(IRQ_TIMER, &timer_isr))
        irq_handler_set(IRQ_TIMER, prior);
    irq_line_enable(IRQ_TIMER);
}

private void timer_isr(uint irq) nothrow @nogc
{
    uint pending = reg_read(TIMER0_2_CTL) & INT_FLAG_MASK;
    if (!pending)
        return;

    // The flag does not reliably clear on the first write; the vendor ISR spins too.
    do
        reg_write(TIMER0_2_CTL, (reg_read(TIMER0_2_CTL) & ~INT_FLAG_MASK) | pending);
    while (reg_read(TIMER0_2_CTL) & pending & INT_FLAG_MASK);

    if ((pending & TIMER1_INT) && tick_callback)
        tick_callback();
    if ((pending & TIMER2_INT) && timer2_callback)
        timer2_callback();
}

private void slow_timer_isr(uint irq) nothrow @nogc
{
    timer_isr(irq);
    foreach (i; 0 .. 3)
    {
        immutable uint flag = TIMER0_INT << i;
        if (!(reg_read(TIMER3_5_CTL) & flag))
            continue;
        reg_write(TIMER3_5_CTL, reg_read(TIMER3_5_CTL) & ~(INT_FLAG_MASK | 1u << i));
        clear_flags(TIMER3_5_CTL, flag);
        SlowTimerCallback cb = slow_callback[i];
        slow_callback[i] = null;
        cb(i);
    }
}

// The flag does not reliably clear on the first write; the vendor ISR spins too.
private void clear_flags(uint ctl, uint flags)
{
    while (reg_read(ctl) & flags)
        reg_write(ctl, (reg_read(ctl) & ~INT_FLAG_MASK) | flags);
}

// driver/include/intc_pub.h
private enum uint IRQ_TIMER = 8;

private uint reg_read(uint addr)
{
    return volatileLoad(cast(uint*)(cast(size_t)addr));
}

private void reg_write(uint addr, uint val)
{
    volatileStore(cast(uint*)(cast(size_t)addr), val);
}
