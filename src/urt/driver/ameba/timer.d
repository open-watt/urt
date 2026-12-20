module urt.driver.ameba.timer;

import core.volatile : volatileLoad;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint mtime_freq_hz = 32_768;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = false;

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

private:

__gshared ulong _ticks;

ulong extend(ulong previous, uint tick) pure
    => previous + (tick - cast(uint)previous);

static assert(extend(0xFFFF_FFFEUL, 1) == 0x1_0000_0001UL);
static assert(extend(0x1_0000_0001UL, 1) == 0x1_0000_0001UL);
