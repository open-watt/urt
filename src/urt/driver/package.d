module urt.driver;

nothrow @nogc:

// The platform's usual drivers, for an app_init_drivers() that wants them all.
extern(C) void urt_standard_init()
{
    import urt.driver.wifi : wifi_radio_init, wifi_sta_init, wifi_ap_init;
    urt_platform_init();
    wifi_radio_init();
    wifi_sta_init();
    wifi_ap_init();
}

extern(C) void urt_platform_init()
{
    import urt.driver.uart : uart_init;
    uart_init();

    version (Windows)
    {
        import urt.socket : socket_init;
        socket_init();
    }
    else version (Espressif)
        urt_esp_standard_init();
    else version (MT7621)
    {
        import urt.driver.mt7621.ethernet : fe_init;
        fe_init();
    }
}

private:

version (Espressif)
    extern(C) void urt_esp_standard_init();
