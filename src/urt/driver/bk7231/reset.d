module urt.driver.bk7231.reset;

version (Beken):

import core.volatile : volatileLoad, volatileStore;

import urt.driver.irq : irq_global_disable;
import urt.driver.reset : ResetCause, ResetMark, reset_record_mark;

nothrow @nogc:


noreturn chip_reset()
{
    irq_global_disable();
    enum uint icu_peri_clk_pwd = 0x0080_2008;
    enum uint wdt_clk_pwd = 1 << 8;
    auto clock_power = cast(uint*)icu_peri_clk_pwd;
    volatileStore(clock_power, volatileLoad(clock_power) | wdt_clk_pwd);
    // Watchdog control uses the 0x5A and 0xA5 key sequence.
    auto wdt_ctrl = cast(uint*)0x0080_2900;
    volatileStore(wdt_ctrl, 0x005A_0010);
    volatileStore(wdt_ctrl, 0x00A5_0010);
    volatileStore(clock_power, volatileLoad(clock_power) & ~wdt_clk_pwd);
    for (;;)
    {}
}

version (BK7231N)
{
    bool bootloader_reset()
    {
        // The UART flasher must already be listening for the bootloader handshake.
        reset_record_mark(ResetMark.deliberate);
        chip_reset();
    }
}

ResetCause chip_reset_cause()
{
    version (BekenNative)
    {
        import urt.driver.reset : reset_record_take;

        // The BK7238 loader may consume the watchdog flag. CEN clears the retained
        // record, while a watchdog reset preserves it. A running mark from this
        // image means it reset before reaching a software reset or trap handler.
        // Taking the record caches the previous mark for subsequent callers.
        const flag = volatileLoad(cast(uint*)0x0080_0150) & (1 << 16);
        final switch (reset_record_take())
        {
            case ResetMark.deliberate: return ResetCause.software;
            case ResetMark.suspected_oom:
            case ResetMark.crashed:    return ResetCause.crash;
            case ResetMark.running:    return ResetCause.watchdog;
            case ResetMark.updated:
            case ResetMark.none:       return flag ? ResetCause.watchdog : ResetCause.unknown;
        }
    }
    else
    {
        // Both SDKs cache the boot reason in bk_misc_init_start_type.
        switch (bk_misc_get_start_type())
        {
            case 0: return ResetCause.power;
            case 1: return ResetCause.software;
            case 2: return ResetCause.watchdog;
            version (BK7231N)
            {
                case 3: return ResetCause.gpio_wake;
                case 4: return ResetCause.rtc_wake;
            }
            case 5, 9, 10: return ResetCause.crash;
            case 6: return ResetCause.invalid_instruction;
            case 7: return ResetCause.instruction_fault;
            case 8: return ResetCause.data_fault;
            default: return ResetCause.unknown;
        }
    }
}


private:

extern(C) int bk_misc_get_start_type();
