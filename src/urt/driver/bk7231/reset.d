module urt.driver.bk7231.reset;

version (Beken):

import urt.driver.reset : ResetCause;

nothrow @nogc:


ResetCause chip_reset_cause()
{
    // Both SDKs cache the boot reason in bk_misc_init_start_type.
    switch (bk_misc_get_start_type())
    {
        case 0: return ResetCause.power;
        case 1: return ResetCause.software;
        case 2: return ResetCause.watchdog;
        case 5, 6, 7, 8, 9, 10: return ResetCause.crash;
        default: return ResetCause.unknown;
    }
}


private:

extern(C) int bk_misc_get_start_type();
