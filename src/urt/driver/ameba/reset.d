module urt.driver.ameba.reset;

import urt.driver.reset : ResetCause;

nothrow @nogc:


// The bootloader moves the backup register's reset flags to bits 16-21 of REG_LP_SYSTEM_CFG2,
// which BOOT_Reason returns. A brownout outranks the flags that may survive beside it.
ResetCause decode_boot_reason(uint reason) pure
{
    enum uint km0_system = 1 << 16, km0_watchdog = 1 << 17, brownout = 1 << 18;
    enum uint km4_system = 1 << 19, km4_watchdog = 1 << 20, deep_sleep = 1 << 21;
    if (reason & brownout)
        return ResetCause.brownout;
    if (reason & (km4_system | km0_system))
        return ResetCause.software;
    if (reason & (km4_watchdog | km0_watchdog))
        return ResetCause.watchdog;
    if (reason & deep_sleep)
        return ResetCause.unknown;  // uRT never enters deep sleep
    return ResetCause.power;  // the reset pin also leaves no flag
}

unittest
{
    assert(decode_boot_reason(0) == ResetCause.power);
    assert(decode_boot_reason(0xFFC0_FFFF) == ResetCause.power);  // bits outside 16-21 mean nothing
    assert(decode_boot_reason(1 << 19) == ResetCause.software);
    assert(decode_boot_reason(1 << 16) == ResetCause.software);
    assert(decode_boot_reason(1 << 20) == ResetCause.watchdog);
    assert(decode_boot_reason(1 << 17) == ResetCause.watchdog);
    assert(decode_boot_reason(1 << 18) == ResetCause.brownout);
    assert(decode_boot_reason(1 << 21) == ResetCause.unknown);
    // chip_reset sets the system flag and then lets the watchdog fire: the flag names the cause.
    assert(decode_boot_reason((1 << 19) | (1 << 20)) == ResetCause.software);
    assert(decode_boot_reason((1 << 18) | (1 << 19) | (1 << 20)) == ResetCause.brownout);
    assert(decode_boot_reason((1 << 21) | (1 << 20)) == ResetCause.watchdog);
}


version (AmebaD):

import core.volatile : volatileLoad, volatileStore;


enum bool reports_watchdog_cause = true;

// As the SDK reboots: flag a KM4 system reset for the bootloader, then let the KM4
// watchdog reset the whole chip so KM0 and the bootloader run again.
noreturn chip_reset()
{
    asm nothrow @nogc { "cpsid i" ::: "memory"; }
    BKUP_Set(0, km4_system_reset);
    watchdog_expire();
}

ResetCause chip_reset_cause()
    => decode_boot_reason(BOOT_Reason());


private:

enum uint km4_system_reset = 1 << 3;

noreturn watchdog_expire()
{
    // The SDK's 5 ms setting: divider 166 on the shortest count, reset mode, flags cleared.
    enum uint watchdog = 0x4000_2800;
    enum uint reset_mode = 1u << 30, clear_interrupt = 1u << 31, clear_count = 1u << 24, enable = 1u << 16;
    volatileStore(cast(uint*)watchdog, 166u | clear_count | reset_mode | clear_interrupt);
    volatileStore(cast(uint*)watchdog, volatileLoad(cast(uint*)watchdog) | enable);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    for (;;)
    {}
}

extern(C) void BKUP_Set(uint index, uint mask);
extern(C) uint BOOT_Reason();
