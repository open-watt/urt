module urt.driver.bk7231;

public import urt.driver.bk7231.irq;
public import urt.driver.bk7231.pbuf : BekenEthernetInputHandler, beken_ethernet_input_handler;
public import urt.driver.bk7231.timer;
public import urt.driver.bk7231.uart;

import urt.driver.irq : irq_global_enable;
import urt.driver.uart : UartConfig;

@nogc nothrow:

// Called before .data is materialised and may only use rodata and its arguments.
extern(C) bool unpack_ram()
{
    import urt.zip : uncompress;

    const(ubyte)* src = &_tdata_load;
    size_t available = cast(size_t)&_flash_end - cast(size_t)src;
    size_t length = cast(size_t)&_data_end - cast(size_t)&_tdata_start;
    size_t output_length = void;
    return uncompress(src[0 .. available], (&_tdata_start)[0 .. length], output_length) && output_length == length;
}

extern(C) void sys_init()
{
    import urt.mem.pagepool : page_pool_init;

    install_exception_vectors();
    __register_frame_info(&__eh_frame_start, &__eh_frame_object);

    uart_hw_init(0, UartConfig.init);
    page_pool_init();
    version (BekenNative)
        icu_init();
    else
    {
        set_printf_port(1);
        bk_misc_init_start_type();
        vendor_driver_init();
        version (BK7231N)
            bk_misc_check_start_type();
        func_init_basic();
    }

    timer_hw_init();
    version (unittest) version (BekenNative)
    {
        // The BK7238's loader leaves its watchdog running and no test feeds it.
        import urt.driver.bk7231.watchdog : wdt_stop;
        wdt_stop();
    }
    irq_global_enable();
}

private:

extern(C) extern __gshared ubyte _tdata_load, _tdata_start, _data_end, _flash_end;
extern(C) extern const ubyte __eh_frame_start;

align((void*).alignof) ubyte[48] __eh_frame_object;

extern(C)
{
    void __register_frame_info(const void*, void*);
    void do_irq();
    void do_fiq();
    void do_swi();
    void do_undefined();
    void do_pabort();
    void do_dabort();
    void do_reserved();
    void set_printf_port(ubyte port);
    void bk_misc_init_start_type();
    version (BK7231N)
        void bk_misc_check_start_type();
    uint func_init_basic();

    version (BekenNative)
        uint drv_model_init();
    else
        void drv_model_init();
    void sctrl_init();
    void icu_init();
    void wdt_init();
    void flash_init();
    void bk_timer_init();
}

// The SDK's driver_init() also brings up i2c, irda, BLE and the wifi blob's devices.
void vendor_driver_init()
{
    drv_model_init();
    sctrl_init();
    icu_init();
    wdt_init();
    flash_init();
    // RF calibration hangs without it; it rewrites Timer0, so it must precede timer_hw_init.
    bk_timer_init();
}

void install_exception_vectors()
{
    alias Handler = extern(C) void function() nothrow @nogc;
    auto slot = cast(Handler*)cast(size_t)0x0040_0000;
    slot[0] = &do_irq;
    slot[1] = &do_fiq;
    slot[2] = &do_swi;
    slot[3] = &do_undefined;
    slot[4] = &do_pabort;
    slot[5] = &do_dabort;
    slot[6] = &do_reserved;
}

version (BekenNative)
{
    extern(C) noreturn bk_trap_udef()
    {
        trap_reset();
    }

    extern(C) noreturn bk_trap_dabt()
    {
        trap_reset();
    }

    extern(C) noreturn bk_trap_pabt()
    {
        trap_reset();
    }

    extern(C) noreturn bk_trap_resv()
    {
        trap_reset();
    }

    noreturn trap_reset()
    {
        import urt.driver.reset : reset_record_crash, system_reset;
        reset_record_crash();
        system_reset();
    }
}
