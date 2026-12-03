module urt.driver.stm32.reset;

version (STM32):

import core.volatile : volatileStore;

import urt.driver.reset : ResetMark, reset_record_mark;
import urt.driver.stm32 : reboot_to_bootloader;

public import urt.driver.stm32 : chip_reset_cause = rcc_reset_cause;

nothrow @nogc:


enum bool reports_watchdog_cause = true;

noreturn chip_reset()
{
    asm @nogc nothrow { "dsb sy" ::: "memory"; }
    volatileStore(cast(uint*)0xE000ED0C, 0x05FA_0004);    // AIRCR SYSRESETREQ
    asm @nogc nothrow { "dsb sy" ::: "memory"; }
    for (;;)
    {}
}

bool bootloader_reset()
{
    reset_record_mark(ResetMark.deliberate);
    reboot_to_bootloader();
}
