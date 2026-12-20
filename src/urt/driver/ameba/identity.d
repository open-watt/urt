module urt.driver.ameba.identity;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.ameba.timer : mtime_read;
import urt.driver.irq : irq_critical;
import urt.driver.timer : TimerRequest, periodic_set, timer_cancel;
import urt.time : dur;
import urt.hash : fnv1a64;

nothrow @nogc:

ulong chip_unique_id()
{
    if (auto id = factory_id())
        return id;
    return flash_id();
}

// A timed-out request may already be in KM0's interrupt snapshot. Keep draining it
// on SysTick rather than clearing the bit underneath the handler.
private void drain_flash_request(void*)
{
    if (_draining && parked())
    {
        release_km0();
        timer_cancel(_drain);
        _draining = false;
    }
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

void release_km0()
{
    asm @nogc nothrow { "dsb sy; sev" ::: "memory"; }
}

ulong factory_id()
{
    align(4) ubyte[1024] map;
    if (!EFUSE_LogicalMap_Read(map.ptr))
        return 0;

    const mac = map[0x11a .. 0x120];
    static immutable ubyte[6] blank = 0;
    static immutable ubyte[6] erased = 0xff;
    static immutable ubyte[6] fallback = [0, 0xe0, 0x4c, 0x87, 0x21, 1];
    if (mac == blank[] || mac == erased[] || mac == fallback[])
        return 0;
    immutable id = fnv1a64(mac);
    return id ? id : 1;
}

// The factory KM0 parks on IPC channel 2 while ROM temporarily takes SPIC out of XIP mode.
ulong flash_id()
{
    ubyte[12] data;
    {
        auto guard = irq_critical();
        if (_draining || pending() || !(volatileLoad(cast(uint*)(ipc + 0x1c)) & request))
            return 0;
        volatileStore(cast(uint*)(ipc + 0x20 + 4 * channel), 0u);
        IPC_INTRequest(ipc, channel);
        asm @nogc nothrow { "dsb sy" ::: "memory"; }
        immutable start = mtime_read();
        while (!parked())
        {
            if (mtime_read() - start >= 328)
            {
                _draining = periodic_set(_drain, dur!"msecs"(10), &drain_flash_request);
                return 0;
            }
        }
        scope(exit) release_km0();

        FLASH_RxCmd(0x9f, 3, data.ptr);
        if (data[0] != 0x68 || data[1] != 0x40 || data[2] != 0x16)
            return 0;
        FLASH_RxCmd(0x4b, data.length, data.ptr);
    }
    // The 64-bit factory ID, first byte most significant, as the flash reports it.
    const uid = data[4 .. $];
    foreach (b; uid[1 .. $])
        if (b != uid[0])
        {
            ulong id;
            foreach (x; uid)
                id = id << 8 | x;
            return id;
        }
    return 0;
}

extern(C) uint EFUSE_LogicalMap_Read(ubyte* map);
extern(C) void IPC_INTRequest(uint ipc, ubyte channel);
extern(C) void FLASH_RxCmd(ubyte cmd, uint length, ubyte* data);
