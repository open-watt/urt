// The independent watchdog: a 12-bit down-counter on the 40 kHz LSI. Once started nothing stops it
// short of a reset, so wdt_stop only buys a full period.
module urt.driver.ch32.watchdog;

import urt.driver.ch32 : rcc_base;
import urt.driver.ch32.gpio : gpio_output_init, gpio_output_toggle;
import urt.driver.gpio : DriveMode;
import urt.driver.reset : ResetCause;

import core.volatile;

nothrow @nogc:

enum uint wdt_max_ms = 0xFFF * 256 / (lsi_hz / 1000);

void wdt_start(uint timeout_ms)
{
    uint prescale = 0;
    while (prescale < 6 && timeout_ms * (lsi_hz / 1000) > 0xFFF * (4u << prescale))
        ++prescale;
    uint reload = timeout_ms * (lsi_hz / 1000) / (4u << prescale);

    volatileStore(reg(iwdg_ctlr), key_unlock);
    while (volatileLoad(reg(iwdg_statr)) & (statr_pvu | statr_rvu))
    {}
    volatileStore(reg(iwdg_pscr), prescale);
    volatileStore(reg(iwdg_rldr), reload < 0xFFF ? (reload ? reload : 1) : 0xFFF);
    wdt_feed();
    volatileStore(reg(iwdg_ctlr), key_start);
}

void wdt_feed()
{
    volatileStore(reg(iwdg_ctlr), key_reload);
    external_wdt_feed();
}

// The NB183's supervisor chip pulls NRST 1.6 s after the last edge on PE2, and nothing disables it.
version (EbyteNB183)
{
    private enum uint wdi_pin = 4 * 16 + 2;

    void external_wdt_init()
    {
        gpio_output_init(wdi_pin, true, DriveMode.open_drain);
        external_wdt_feed();
    }

    void external_wdt_feed()
    {
        gpio_output_toggle(wdi_pin);
    }
}
else
{
    void external_wdt_init() {}
    void external_wdt_feed() {}
}

void wdt_stop()
{
    wdt_feed();
}

ResetCause watchdog_reset_cause()
    => _reset_cause;

// Every reset source drives NRST, so the pin flag alone is the reset line itself. The flags stay latched
// across later resets until cleared, so this runs once at boot.
void watchdog_latch_cause()
{
    uint* rstsckr = cast(uint*)(rcc_base + rcc_rstsckr);
    immutable flags = volatileLoad(rstsckr);
    volatileStore(rstsckr, flags | rstsckr_rmvf);
    if (flags & (rstsckr_iwdgrstf | rstsckr_wwdgrstf))
        _reset_cause = ResetCause.watchdog;
    else if (flags & rstsckr_porrstf)
        _reset_cause = ResetCause.power;
    else if (flags & rstsckr_sftrstf)
        _reset_cause = ResetCause.software;
    else
        _reset_cause = flags & rstsckr_pinrstf ? ResetCause.pin : ResetCause.unknown;
}


private:

enum uint lsi_hz = 40_000;

enum size_t iwdg_base  = 0x4000_3000;
enum uint   iwdg_ctlr  = 0x00;
enum uint   iwdg_pscr  = 0x04;
enum uint   iwdg_rldr  = 0x08;
enum uint   iwdg_statr = 0x0C;

enum uint key_unlock = 0x5555;
enum uint key_reload = 0xAAAA;
enum uint key_start  = 0xCCCC;

enum uint statr_pvu = 1 << 0;
enum uint statr_rvu = 1 << 1;

enum uint rcc_rstsckr      = 0x24;
enum uint rstsckr_rmvf     = 1 << 24;
enum uint rstsckr_pinrstf  = 1 << 26;
enum uint rstsckr_porrstf  = 1 << 27;
enum uint rstsckr_sftrstf  = 1 << 28;
enum uint rstsckr_iwdgrstf = 1 << 29;
enum uint rstsckr_wwdgrstf = 1 << 30;

__gshared ResetCause _reset_cause;

uint* reg(uint offset)
    => cast(uint*)(iwdg_base + offset);
