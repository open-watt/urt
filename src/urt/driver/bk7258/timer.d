module urt.driver.bk7258.timer;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bk7258 : cpu_hz;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint mtime_freq_hz = cpu_hz;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = true;

// The core's cycle counter, which runs through wfi. The peripheral timers take a handshake to read. SysTick samples
// it well within its 17 second wrap.
ulong mtime_read()
{
    auto guard = irq_critical();
    return _ticks = extend(_ticks, cycles());
}

version (StockFreeRTOS)
{
    // The kernel owns SysTick. Sample DWT every tick and deliver due compares.
    void timer_compare_arm(ulong deadline)
    {
        auto guard = irq_critical();
        _deadline = deadline;
    }

    extern(C) void vApplicationTickHook()
    {
        import urt.driver.timer : timer_compare_fired;
        {
            auto guard = irq_critical();
            if (mtime_read() < _deadline)
                return;
            _deadline = ulong.max;
        }
        timer_compare_fired();
    }
}
else
{
// SysTick counts the same clock over 24 bits, so a deadline past 69 ms is reached in steps.
void timer_compare_arm(ulong deadline)
{
    volatileStore(cast(uint*)csr, 0u);
    volatileStore(cast(uint*)icsr, clear_pending);
    _deadline = deadline;
    immutable now = mtime_read();
    if (deadline <= now)
    {
        volatileStore(cast(uint*)icsr, set_pending);
        return;
    }
    start(deadline - now);
}

extern(C) void bk7258_systick()
{
    import urt.driver.timer : timer_compare_fired;

    {
        // Any other interrupt may arm an earlier deadline.
        auto guard = irq_critical();
        volatileStore(cast(uint*)csr, 0u);
        immutable now = mtime_read();
        if (now < _deadline)
        {
            start(_deadline - now);
            return;
        }
    }
    timer_compare_fired();
}

}

package(urt.driver.bk7258):

uint cycles()
    => volatileLoad(cast(uint*)cyccnt);

void timer_init()
{
    version (StockFreeRTOS)
    {
        import urt.driver.irq : irq_set_priority, irq_max;
        // Peripheral callbacks can call FromISR. Keep all at or below the syscall ceiling.
        foreach (irq; 0 .. irq_max)
            irq_set_priority(irq, 0xc0);
    }
    else
        volatileStore(cast(ubyte*)systick_priority, ubyte.max);
    volatileStore(cast(uint*)demcr, volatileLoad(cast(uint*)demcr) | 1u << 24);
    volatileStore(cast(uint*)dwt_ctrl, volatileLoad(cast(uint*)dwt_ctrl) | 1u);
}

private:

enum uint dwt_ctrl = 0xe000_1000;
enum uint cyccnt = 0xe000_1004;
enum uint demcr = 0xe000_edfc;
enum uint csr = 0xe000_e010;
enum uint reload = 0xe000_e014;
enum uint current = 0xe000_e018;
enum uint icsr = 0xe000_ed04;
enum uint systick_priority = 0xe000_ed23;
enum uint clear_pending = 1u << 25;
enum uint set_pending = 1u << 26;

__gshared ulong _ticks;
__gshared ulong _deadline = ulong.max;

void start(ulong delay)
{
    volatileStore(cast(uint*)reload, reload_value(delay));
    volatileStore(cast(uint*)current, 0u);
    volatileStore(cast(uint*)csr, 7u);
}

uint reload_value(ulong ticks) pure
    => ticks > 0xff_ffff ? 0xff_ffff : cast(uint)ticks;

ulong extend(ulong previous, uint tick) pure
    => previous + (tick - cast(uint)previous);

static assert(extend(extend(0xffff_ff00UL, 0x100), 0x300) == 0x1_0000_0300UL);
static assert(extend(0x1_0000_0001UL, 1) == 0x1_0000_0001UL);
static assert(reload_value(1) == 1 && reload_value(ulong.max) == 0xff_ffff);
