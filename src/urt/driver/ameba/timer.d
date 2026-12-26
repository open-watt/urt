module urt.driver.ameba.timer;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint mtime_freq_hz = 32_768;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = true;

// Boot ROM starts TIMM00. KM0 shares it, so never reset it. Sample at least once per 36-hour wrap.
ulong mtime_read()
{
    auto guard = irq_critical();
    auto counter = cast(uint*)0x48002014;
    immutable a = volatileLoad(counter);
    immutable b = volatileLoad(counter);
    immutable tick = a == b ? b : volatileLoad(counter);
    return _ticks = extend(_ticks, tick);
}

// Even an empty schedule needs a sample before TIMM00 wraps.
extern(C) void ameba_timer_init()
{
    version (StockFreeRTOS)
    {
        import urt.driver.irq : init_kernel_priorities, irq_max;
        init_kernel_priorities(irq_max);
    }
    timer_compare_arm(ulong.max);
}

version (StockFreeRTOS)
{
    // FreeRTOS owns SysTick. Sample TIMM00 at each kernel tick for 1 ms deadlines.
    private __gshared ulong next_alarm;
    void timer_compare_arm(ulong deadline)
    {
        auto guard = irq_critical();
        next_alarm = deadline;
    }

    extern(C) void vApplicationTickHook()
    {
        import urt.driver.timer : timer_compare_fired;
        {
            auto guard = irq_critical();
            if (mtime_read() < next_alarm)
                return;
            next_alarm = ulong.max;
        }
        timer_compare_fired();
    }
}
else
{
    // SysTick wakes KM4 only. The scheduler rechecks TIMM00 and rearms for deadlines beyond 24 bits.
    void timer_compare_arm(ulong deadline)
    {
        volatileStore(cast(uint*)csr, 0u);
        volatileStore(cast(uint*)icsr, clear_pending);
        if (!_cpu_hz)
        {
            _cpu_hz = CPU_ClkGet(0);
            volatileStore(cast(ubyte*)systick_priority, ubyte.max);
        }
        _idle = deadline == ulong.max;
        immutable now = mtime_read();
        if (deadline <= now)
        {
            volatileStore(cast(uint*)icsr, set_pending);
            return;
        }
        volatileStore(cast(uint*)reload, reload_value(deadline - now, _cpu_hz));
        volatileStore(cast(uint*)current, 0u);
        volatileStore(cast(uint*)csr, 7u);
    }

    extern(C) void ameba_systick()
    {
        import urt.driver.timer : timer_compare_fired;
        if (_idle)
        {
            mtime_read();
            return;
        }
        volatileStore(cast(uint*)csr, 0u);
        timer_compare_fired();
    }
}

private:

extern(C) uint CPU_ClkGet(ubyte fpga);
__gshared bool _idle;
__gshared uint _cpu_hz;
enum uint csr = 0xe000_e010;
enum uint reload = 0xe000_e014;
enum uint current = 0xe000_e018;
enum uint icsr = 0xe000_ed04;
enum uint systick_priority = 0xe000_ed23;
enum uint clear_pending = 1u << 25;
enum uint set_pending = 1u << 26;

uint reload_value(ulong ticks, uint hz) pure
{
    enum uint limit = 0x00ff_ffff;
    if (ticks >= mtime_freq_hz)
        return limit;
    immutable cycles = (ticks * hz + mtime_freq_hz - 1) / mtime_freq_hz;
    return cycles > limit ? limit : cast(uint)cycles - 1;
}

static assert(reload_value(1, 200_000_000) == 6103);
static assert(reload_value(8, 200_000_000) == 48828);
static assert(reload_value(ulong.max, 200_000_000) == 0xffffff);

__gshared ulong _ticks;

ulong extend(ulong previous, uint tick) pure
    => previous + (tick - cast(uint)previous);

static assert(extend(extend(0xffff_ff00UL, 0x100), 0x300) == 0x1_0000_0300UL);
static assert(extend(0xFFFF_FFFEUL, 1) == 0x1_0000_0001UL);
static assert(extend(0x1_0000_0001UL, 1) == 0x1_0000_0001UL);
