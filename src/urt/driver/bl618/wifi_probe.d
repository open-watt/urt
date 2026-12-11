module urt.driver.bl618.wifi_probe;

version (BL618RadioProbe):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bl618.wifi_rtos : rtos_task_create, service_radio_tasks;
import urt.driver.bl_common.uart : uart0_hw_puts;
import urt.driver.irq : irq_handler_set, irq_line_enable;

version (BL618WifiTrace)
{
    import urt.driver.bl618.wifi_trace : trace_phase, trace_radio_irq, trace_restore, trace_service, TracePhase;
    import urt.time : getTime, MonoTime, seconds;
}

nothrow @nogc:

void service_wifi_probe()
{
    version (BL618WifiTrace) trace_service();
    version (BL618WifiAdapter) {}
    else if (!attempted)
        start_radio();

    if (radio_started)
        service_radio_tasks();

    version (BL618WifiTrace)
    {
        if (!radio_started)
            return;
        const now = getTime();
        if (now < next_report)
            return;
        next_report = now + 5.seconds;
        trace_number("BL618 Wi-Fi IRQ total ", volatileLoad(&irq_count));
    }
}

bool start_radio()
{
    if (attempted)
        return radio_started;

    attempted = true;
    auto reset = cast(uint*)0x20000540;
    enum wifi_reset = 1U << 4;
    const value = volatileLoad(reset) & ~wifi_reset;
    volatileStore(reset, value);
    volatileStore(reset, value | wifi_reset);
    volatileStore(reset, value);
    auto sram_config = cast(uint*)0x2000060C;
    volatileStore(sram_config, volatileLoad(sram_config) & ~0xFU);

    version (BL618WifiTrace) trace_phase(TracePhase.calibration);
    uart0_hw_puts("BL618 Wi-Fi RF init\r\n");
    if (rfparam_init(0, null, 0))
    {
        version (BL618WifiTrace) trace_phase(TracePhase.radio_failed);
        uart0_hw_puts("BL618 Wi-Fi RF init failed\r\n");
        return false;
    }
    version (BL618WifiTrace) trace_phase(TracePhase.booting);
    uart0_hw_puts("BL618 Wi-Fi RF init complete\r\n");
    tcpip_init(null, null);
    irq_handler_set(70, &wifi_irq);
    irq_line_enable(70);
    radio_started = rtos_task_create(&wifi_main, "fw".ptr, 0, 1536, null, 16, null) == 0;
    return radio_started;
}

void set_radio_country(ubyte[2] country)
{
    if (!attempted && country[0] && country[1])
        conf.country = [cast(char)country[0], cast(char)country[1], '\0'];
}

bool radio_ready()
    => manager_ready;

int start_radio_ap(const(char)* ssid, const(char)* key, const(char)* akm, ubyte channel)
{
    const params = ApParams(ssid, key, akm, channel);
    return wifi_mgmr_ap_start(&params);
}

private:

struct WifiConf
{
    char[3] country;
    int channels;
}

struct ApParams
{
    const(char)* ssid;
    const(char)* key;
    const(char)* akm;
    ubyte channel;
    ubyte channel_type;
    bool dhcp;
    uint max_inactivity;
}

extern(C)
{
    int rfparam_init(uint base, void* parameters, uint apply);
    void tcpip_init(void function(void*) nothrow @nogc done, void* context);
    void wifi_main(void*);
    void interrupt0_handler();
    int wifi_mgmr_init(WifiConf*);
    int wifi_mgmr_ap_start(const(ApParams)*);

    void platform_post_event(int category, int code, ...)
    {
        if (category != 2)
            return;
        version (BL618WifiTrace) trace_number("BL618 Wi-Fi event ", cast(uint)code);
        switch (code)
        {
            case 1:
                uart0_hw_puts("BL618 Wi-Fi firmware ready\r\n");
                wifi_mgmr_init(&conf);
                break;
            case 2:
                uart0_hw_puts("BL618 Wi-Fi manager ready\r\n");
                manager_ready = true;
                version (BL618WifiTrace) trace_phase(TracePhase.manager_ready);
                version (BL618WifiAdapter) {}
                else rtos_task_create(&start_ap, "ap".ptr, 0, 2048, null, 10, null);
                break;
            case 11:
                uart0_hw_puts("BL618 Wi-Fi AP started\r\n");
                goto default;
            default:
                version (BL618WifiAdapter)
                {
                    import urt.driver.bl618.wifi : wifi_vendor_event;
                    wifi_vendor_event(code);
                }
                break;
        }
    }

    void start_ap(void*)
    {
        if (start_radio_ap("OpenWatt-BL618".ptr, null, null, 6))
            uart0_hw_puts("BL618 Wi-Fi AP start failed\r\n");
    }
}

void wifi_irq(uint)
{
    version (BL618WifiTrace)
    {
        const previous = trace_radio_irq();
        volatileStore(&irq_count, volatileLoad(&irq_count) + 1);
    }
    interrupt0_handler();
    version (BL618WifiTrace) trace_restore(previous);
}

version (BL618WifiTrace)
{
    package void trace_number(const(char)[] label, uint value)
    {
        char[12] line = "0x00000000\r\n";
        enum hex = "0123456789abcdef";
        foreach (i; 0 .. 8)
            line[9 - i] = hex[(value >> (i * 4)) & 15];
        uart0_hw_puts(label);
        uart0_hw_puts(line[]);
    }

    __gshared uint irq_count;
    __gshared MonoTime next_report;
}

__gshared bool attempted;
__gshared bool radio_started;
__gshared bool manager_ready;
__gshared WifiConf conf = WifiConf(['A', 'U', '\0'], 0);
