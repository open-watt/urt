module urt.driver.esp32.reset;

version (Espressif):

import urt.driver.reset : ResetCause, ResetMark, reset_record_mark;

nothrow @nogc:


enum bool reports_watchdog_cause = true;

noreturn chip_reset()
{
    esp_restart();
    for (;;)
    {}
}

// Return ESP-IDF's reset reason for callers that need more detail than ResetCause.
int idf_reset_reason()
    => esp_reset_reason();

ResetCause chip_reset_cause()
{
    switch (cast(IdfResetReason)idf_reset_reason())
    {
        case IdfResetReason.power_on:
            return ResetCause.power;
        case IdfResetReason.brownout:
            return ResetCause.brownout;
        case IdfResetReason.power_glitch:
            return ResetCause.power_glitch;
        case IdfResetReason.jtag:
            return ResetCause.debugger;
        case IdfResetReason.external_pin:
            return ResetCause.pin;
        case IdfResetReason.software:
            return ResetCause.software;
        case IdfResetReason.interrupt_watchdog:
        case IdfResetReason.task_watchdog:
        case IdfResetReason.other_watchdog:
            return ResetCause.watchdog;
        case IdfResetReason.panic:
        case IdfResetReason.efuse_error:
        case IdfResetReason.cpu_lockup:
            return ResetCause.crash;
        default:
            return ResetCause.unknown;
    }
}

version (ESP32)
{
    bool bootloader_reset()
    {
        enum int rtc_gpio_mode_output_only = 1;
        rtc_gpio_init(0);
        rtc_gpio_set_direction(0, rtc_gpio_mode_output_only);
        rtc_gpio_set_level(0, 0);
        rtc_gpio_hold_en(0);
        reset_record_mark(ResetMark.deliberate);
        chip_reset();
    }
}


private:

// Values from ESP-IDF's esp_reset_reason_t with a portable ResetCause counterpart.
enum IdfResetReason
{
    power_on = 1,
    external_pin = 2,
    software = 3,
    panic = 4,
    interrupt_watchdog = 5,
    task_watchdog = 6,
    other_watchdog = 7,
    brownout = 9,
    jtag = 12,
    efuse_error = 13,
    power_glitch = 14,
    cpu_lockup = 15,
}

extern (C)
{
    void esp_restart();
    int esp_reset_reason();
    int rtc_gpio_init(int gpio);
    int rtc_gpio_set_direction(int gpio, int mode);
    int rtc_gpio_set_level(int gpio, uint level);
    int rtc_gpio_hold_en(int gpio);
}
