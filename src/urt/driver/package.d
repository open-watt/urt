module urt.driver;

nothrow @nogc:

// Every driver's init, for an app_init_drivers() that wants them all.
extern(C) void urt_standard_init()
{
    import urt.driver.uart : uart_init;
    import urt.driver.i2c : i2c_init;
    import urt.driver.nvs : nvs_init;
    import urt.driver.ethernet : eth_init;
    import urt.driver.wifi : wifi_radio_init, wifi_sta_init, wifi_ap_init;
    urt_platform_init();
    uart_init();
    nvs_init();
    eth_init();
    wifi_radio_init();
    wifi_sta_init();
    wifi_ap_init();
    i2c_init();

    import urt.file : EmbeddedFileWorkerSupported, FileQueueSupported;
    import urt.file : mount_file_backend;
    static if (FileQueueSupported)
    {
        import urt.driver.fs.native : register_native_filesystem;
        if (register_native_filesystem())
            mount_file_backend("", "native");
    }
    static if (EmbeddedFileWorkerSupported)
    {
        version (UseLittleFS)
        {
            import urt.driver.fs.littlefs : register_littlefs_filesystem;
            register_littlefs_filesystem();
        }
        version (UseSpiffs)
        {
            import urt.driver.fs.spiffs : register_spiffs_filesystem;
            register_spiffs_filesystem();
        }
        version (UseTuyaUF)
        {
            import urt.driver.fs.tuya_uf : register_tuya_uf_filesystem;
            register_tuya_uf_filesystem();
        }
    }
}

// Bring-up every app needs beyond the platform's boot.
extern(C) void urt_platform_init()
{
    version (Windows)
    {
        import urt.socket : socket_init;
        socket_init();
    }
    else version (Espressif)
        urt_esp_platform_init();
}

private:

version (Espressif)
    extern(C) void urt_esp_platform_init();
