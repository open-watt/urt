module urt.driver.mt7621.reset;

version (MT7621):

import urt.driver.reset : ResetCause;
import urt.driver.mt7621 : mmio_read, mmio_write, sysctl_base, sysc_rstctrl;

nothrow @nogc:


enum bool reports_watchdog_cause = true;

noreturn chip_reset()
{
    mmio_write(sysctl_base + sysc_rstctrl, 1);
    for (;;)
    {}
}

version (RouterBoot)
{
    bool bootloader_reset()
    {
        import urt.driver.routerboot : netboot_once;
        if (!netboot_once())
            return false;
        chip_reset();
    }
}

ResetCause chip_reset_cause()
    => _cause;

void latch_reset_cause()
{
    immutable uint status = mmio_read(sysc_rststat);
    // The cause bits are W1C. Write back the watchdog configuration in the same register.
    mmio_write(sysc_rststat, status);
    if (status & rststat_wdt)
        _cause = ResetCause.watchdog;
    else if (status & rststat_software)
        _cause = ResetCause.software;
}


private:

enum uint sysc_rststat = sysctl_base + 0x38;
enum uint rststat_wdt = 1 << 1;
enum uint rststat_software = 1 << 2;

__gshared ResetCause _cause;
