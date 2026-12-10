module urt.driver.qualcomm.watchdog;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

void wdt_start(uint timeout_ms)
{
    import urt.util : min, max;

    const ticks = cast(uint)min(cast(ulong)max(timeout_ms, 1u) * sleep_clock_hz / 1000, max_ticks);
    wdt_stop();
    wdt_feed();
    // Bark and bite share the deadline: no bark interrupt is handled.
    write(bark_time, ticks);
    write(bite_time, ticks);
    write(control, 1);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

void wdt_feed() => write(reload, 1);
void wdt_stop() => write(control, 0);

void wdt_latch_reset()
{
    _watchdog_reset = (volatileLoad(cast(uint*)(base + status)) & 1) != 0;
}

enum bool reports_watchdog_cause = true;

auto chip_reset_cause()
{
    import urt.driver.reset : ResetCause;

    return _watchdog_reset ? ResetCause.watchdog : ResetCause.unknown;
}

private:

// KPSS watchdog from the Linux ipq4019 and ipq6018 dtsi and the qcom-wdt driver.
enum size_t base = 0x0b01_7000;
enum uint reload = 0x04, control = 0x08, status = 0x0c, bark_time = 0x10, bite_time = 0x14;
enum uint sleep_clock_hz = 32_000, max_ticks = 0x0f_ffff;

__gshared bool _watchdog_reset;

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(base + offset), value);
}
