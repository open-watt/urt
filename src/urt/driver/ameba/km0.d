// KM0 executes from the same SPI flash as KM4. Before ROM takes the flash controller out of
// XIP mode, the factory KM0 is asked to park in its IPC channel 2 handler until released.
module urt.driver.ameba.km0;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.ameba.timer : mtime_read;
import urt.driver.timer : TimerRequest, periodic_set, timer_cancel;
import urt.time : dur;

nothrow @nogc:

// Interrupts must stay off from before this call until km0_release().
bool km0_park()
{
    if (_draining || pending() || !(volatileLoad(cast(uint*)(ipc + 0x1c)) & request))
        return false;
    volatileStore(cast(uint*)(ipc + 0x20 + 4 * channel), 0u);
    IPC_INTRequest(ipc, channel);
    asm @nogc nothrow { "dsb sy" ::: "memory"; }
    immutable start = mtime_read();
    while (!parked())
    {
        if (mtime_read() - start >= 328)
        {
            _draining = periodic_set(_drain, dur!"msecs"(10), &drain_request);
            return false;
        }
    }
    return true;
}

void km0_release()
{
    asm @nogc nothrow { "dsb sy; sev" ::: "memory"; }
}


private:

enum ipc = 0x4000_6000;
enum channel = 2;
enum request = 1u << channel;
__gshared bool _draining;
__gshared TimerRequest _drain;

bool pending() => (volatileLoad(cast(uint*)(ipc + 0x14)) & request) != 0;

// KM0 ROM clears the request immediately before dispatching the two-WFE handler.
bool parked() => !pending() && (volatileLoad(cast(uint*)0x4800_0204) & (1u << 4)) != 0;

// A timed-out request may already be in KM0's interrupt snapshot. Keep draining it
// on SysTick rather than clearing the bit underneath the handler.
void drain_request(void*)
{
    if (_draining && parked())
    {
        km0_release();
        timer_cancel(_drain);
        _draining = false;
    }
}

extern(C) void IPC_INTRequest(uint ipc, ubyte channel);
