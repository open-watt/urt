module urt.driver.bk7258.reset;

import core.volatile : volatileStore;
import urt.driver.bk7258 : cpu_hz, pmu_base, reg_read, reg_write, SysReg, sys_read, sys_write;
import urt.driver.bk7258.flash : reads_restore;
import urt.driver.reset : ResetCause;

nothrow @nogc:

enum bool reports_watchdog_cause = true;

// A core reset request restarts the boot ROM and keeps SRAM above the bootloader's 72 KB; a watchdog reset clears it all.
noreturn chip_reset()
{
    asm nothrow @nogc { "cpsid i" ::: "memory"; }
    set_reason(reason_software);
    version (BK7258Wlan)
        radio_reset();
    reads_restore();
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    volatileStore(cast(uint*)0xe000_ed0c, 0x05fa_0004u);    // AIRCR SYSRESETREQ
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    for (;;)
    {}
}

ResetCause chip_reset_cause()
    => _cause;

void persist_writeback(const(void)* data, size_t length)
{
    enum uint dccmvac = 0xe000_ef68, line = 32;

    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    immutable end = cast(uint)data + length;
    for (uint at = cast(uint)data & ~(line - 1); at < end; at += line)
        reg_write(dccmvac, at);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

package(urt.driver.bk7258):

// PMU register 0 survives a core reset alone. Its latched copy also survives the watchdog and the reset pin.
void latch_reset_cause()
{
    if ((reg_read(pmu_latched) & reason_mask) == reason_watchdog)
        _cause = ResetCause.watchdog;
    else if ((reg_read(pmu_control) & reason_mask) == reason_software)
        _cause = ResetCause.software;
    else if ((reg_read(pmu_latched) & reason_mask) == reason_running)
        _cause = ResetCause.unknown;
    else
        _cause = ResetCause.power;
    latch_reason(reason_running);
}

void latch_watchdog()
{
    latch_reason(reason_watchdog);
}

private:

enum uint pmu_control = pmu_base, pmu_latch = pmu_base + 0x25 * 4, pmu_latched = pmu_base + 0x7b * 4;
enum uint reason_mask = 0x7f << 24, reason_software = 0x01 << 24, reason_running = 0x52 << 24, reason_watchdog = 0x53 << 24;

__gshared ResetCause _cause;

// A core reset leaves the radio running, to interrupt the next boot before its driver is ready. Losing power puts it back
// as a cold start finds it: powered, with its clocks off.
version (BK7258Wlan) void radio_reset()
{
    import urt.driver.bk7258.timer : cycles;

    enum uint bluetooth = 1 << 8, mac = 1 << 9, phy = 1 << 10, ofdm = 1 << 13;
    enum uint domains = bluetooth | mac | phy | ofdm;
    version (BK7239N)
        enum uint clocks = 0x3f << 24;
    else
        enum uint clocks = 0xf << 24;

    sys_write(SysReg.power, sys_read(SysReg.power) | domains);
    sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) & ~clocks);
    immutable start = cycles();
    while (cycles() - start < cpu_hz / 10_000)
    {}
    sys_write(SysReg.power, sys_read(SysReg.power) & ~domains);
}

void latch_reason(uint reason)
{
    set_reason(reason);
    reg_write(pmu_latch, 0x424b_55aa);
    reg_write(pmu_latch, 0xbdb4_aa55);
}

void set_reason(uint reason)
{
    reg_write(pmu_control, (reg_read(pmu_control) & ~reason_mask) | reason);
}
