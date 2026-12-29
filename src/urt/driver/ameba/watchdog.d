/// KM4's watchdog, which counts the 32 kHz clock. It resets the whole chip, so KM0 and the bootloader run again.
module urt.driver.ameba.watchdog;

version (AmebaD):

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum uint wdt_max_ms = 510_000;

void wdt_start(uint timeout_ms)
{
    watchdog_run(Count._255, divider(timeout_ms < wdt_max_ms ? timeout_ms : wdt_max_ms));
}

void wdt_feed()
{
    volatileStore(control, volatileLoad(control) | clear_count);
}

void wdt_stop()
{
    volatileStore(control, volatileLoad(control) & ~enable);
}


package:

enum Count : uint
{
    _1 = 0,
    _255 = 7 << 25,
}

/// Expires after `count` periods of `divider` + 1 clocks. The divider is at least 1.
void watchdog_run(Count count, uint divider)
{
    volatileStore(control, divider | count | clear_count | reset_mode | clear_interrupt);
    volatileStore(control, volatileLoad(control) | enable);
}


private:

enum uint* control = cast(uint*)0x4000_2800;
enum uint enable = 1 << 16, clear_count = 1 << 24, reset_mode = 1 << 30, clear_interrupt = 1u << 31;

// 255 clocks at 32768 Hz are 31875 / 4096 ms.
uint divider(uint ms) pure
{
    immutable uint clocks = (ms * 4096 + 31_874) / 31_875;
    return clocks > 2 ? clocks - 1 : 1;
}

static assert(divider(0) == 1 && divider(5000) == 642 && divider(wdt_max_ms) == 0xFFFF);
