module urt.driver.rp2350.reset;

version (RP2):

import urt.driver.reset : ResetCause, ResetMark, reset_record_mark;
import urt.driver.rp2350 : mmio_read, mmio_write, watchdog_base, watchdog_reset_all;
import urt.driver.rp2350.bootrom;
import urt.driver.rp2350.watchdog : watchdog_reset_cause;

nothrow @nogc:


enum bool reports_watchdog_cause = true;

noreturn chip_reset()
{
    // Reset the peripherals as well as the core without setting ROM boot parameters.
    watchdog_reset_all();
    mmio_write(watchdog_base, 1u << 31);
    for (;;)
    {}
}

version (RP2040)
bool bootloader_reset()
{
    alias UsbBoot = extern(C) void function(uint, uint) nothrow @nogc;
    auto boot = cast(UsbBoot)rom_func_lookup(rom_code('U', 'B'));
    if (!boot)
        return false;
    reset_record_mark(ResetMark.deliberate);
    boot(0, 0);
    return false;
}
else
bool bootloader_reset()
{
    if (!rom_reboot(RebootType.bootsel))
        return false;
    reset_record_mark(ResetMark.deliberate);
    return true;
}

ResetCause chip_reset_cause()
{
    immutable watchdog = watchdog_reset_cause();
    if (watchdog != ResetCause.unknown)
        return watchdog;

    version (RP2040)
    {
        immutable flags = mmio_read(0x4006_4008); // VREG_AND_CHIP_RESET.CHIP_RESET
        if (flags & (1 << 20))
            return ResetCause.debugger;
        if (flags & (1 << 16))
            return ResetCause.pin;
        return flags & (1 << 8) ? ResetCause.power : ResetCause.unknown;
    }
    else
    {
        // CHIP_RESET covers resets outside the watchdog block.
        enum uint powman_chip_reset = 0x4010_002C;
        immutable uint flags = mmio_read(powman_chip_reset);
        if (flags & (1 << 26))
            return ResetCause.power_glitch;
        if (flags & ((1 << 21) | (1 << 19)))
            return ResetCause.debugger;
        if (flags & (1 << 18))
            return ResetCause.pin;
        if (flags & (1 << 16))
            return ResetCause.power;
        if (flags & (1 << 17))
            return ResetCause.brownout;
        if (flags & ((1 << 28) | (1 << 24) | (1 << 23) | (1 << 22)))
            return ResetCause.watchdog;
        return flags & (1 << 27) ? ResetCause.software : ResetCause.unknown;
    }
}
