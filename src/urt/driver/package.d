module urt.driver;

nothrow @nogc:

// The platform's usual drivers, for an app_init_drivers() that wants them all.
extern(C) void urt_standard_init()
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
