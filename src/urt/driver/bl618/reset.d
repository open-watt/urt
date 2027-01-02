module urt.driver.bl618.reset;

version (BL618):

import core.volatile : volatileLoad, volatileStore;

import urt.attribute : critical;
import urt.driver.bl808.watchdog : wdt_stop;
import urt.driver.reset : ResetCause, ResetMark, reset_record_mark;

nothrow @nogc:


enum bool reports_watchdog_cause = true;

noreturn chip_reset()
{
    reset(false);
}

bool bootloader_reset()
{
    reset_record_mark(ResetMark.deliberate);
    reset(true);
}

ResetCause chip_reset_cause()
    => _cause;

void latch_reset_cause()
{
    auto reg = cast(uint*)hbn_glb;
    const uint value = volatileLoad(reg);
    if (value & (1 << 11))
        _cause = ResetCause.brownout;
    else if (value & (1 << 7))
        _cause = ResetCause.watchdog;
    else if (value & (1 << 9))
        _cause = ResetCause.software;
    else if (value & (1 << 10))
        _cause = ResetCause.pin;
    else if (value & (1 << 8))
        _cause = ResetCause.power;
    volatileStore(reg, value | (1 << 13));
}


private:

@critical noreturn reset(bool download)
{
    asm nothrow @nogc { "csrci mstatus, 8"; }
    alias ResetFn = extern(C) int function() nothrow @nogc;
    if (download)
    {
        wdt_stop();
        // Match the BL616/BL618 SDK's interface reboot sequence before invoking ROM POR.
        alias DelayFn = extern(C) int function(uint) nothrow @nogc;
        alias PeripheralResetFn = extern(C) int function(uint) nothrow @nogc;
        auto delay_ms = cast(DelayFn)rom_entry(rom_delay_ms);
        auto reset_peripheral = cast(PeripheralResetFn)rom_entry(rom_reset_peripheral);

        update(hbn_rsv2, 0xFC00_0000, (4 << 28) | (1 << 26));
        update(hbn_glb, 3 << 3, 0);         // select RC32K
        delay_ms(1);
        update(hbn_xtal32k, (1 << 18) | (1 << 19), 1 << 21);
        update(pds_usb_ctl, 0, 1 << 5);     // restore the USB device role
        foreach (peripheral; [4u, 8, 9, 10, 11])
            reset_peripheral(peripheral);
        delay_ms(10);
        (cast(ResetFn)rom_entry(rom_por_reset))();
    }
    else
        (cast(ResetFn)rom_entry(rom_system_reset))();

    for (;;)
    {}
}

enum uint hbn_glb = 0x2000_F030;
enum uint hbn_rsv2 = 0x2000_F108;
enum uint hbn_xtal32k = 0x2000_F204;
enum uint pds_usb_ctl = 0x2000_E500;
enum uint rom_api_table = 0x9001_5800;
enum rom_delay_ms = 21;
enum rom_reset_peripheral = 89;
enum rom_por_reset = 118;
enum rom_system_reset = 119;

__gshared ResetCause _cause;

pragma(inline, true)
uint rom_entry(size_t index)
    => volatileLoad(cast(uint*)rom_api_table + index);

pragma(inline, true)
void update(uint address, uint mask, uint bits)
{
    auto reg = cast(uint*)address;
    volatileStore(reg, (volatileLoad(reg) & ~mask) | bits);
}
