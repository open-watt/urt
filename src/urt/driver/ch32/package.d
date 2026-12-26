module urt.driver.ch32;

public import urt.driver.ch32.irq;
public import urt.driver.ch32.timer;

import urt.driver.irq : irq_global_enable;
import urt.driver.ch32.watchdog : external_wdt_init, watchdog_latch_cause;
import urt.driver.riscv.exception : exception_init;
import urt.driver.stm32.uart : uart0_hw_puts, uart_hw_init;
import urt.driver.uart : UartConfig, console_uart;

import core.volatile;

@nogc nothrow:

// HSI x12 needs no board crystal. 96 MHz is what every vendor Ethernet example runs: the MDC divider
// tops out at 100 MHz, and flash writes above 120 MHz need HCLK halved around them.
enum uint hsi_hz   = 8_000_000;
enum uint hclk_hz  = hsi_hz * 12;
enum uint pclk1_hz = hclk_hz;
enum uint pclk2_hz = hclk_hz;

enum size_t rcc_base      = 0x4002_1000;
enum uint   rcc_ahbpcenr  = 0x14;
enum uint   rcc_apb2pcenr = 0x18;
enum uint   rcc_apb1pcenr = 0x1C;

enum size_t uid_base = 0x1FFF_F7E8;

void clock_enable(uint enr, uint bit)
{
    uint* r = cast(uint*)(rcc_base + enr);
    volatileStore(r, volatileLoad(r) | 1u << bit);
}

// PCFR2 holds a 2-bit remap field per peripheral; PCFR1 also carries SWJ_CFG, which a careless write disables.
void afio_remap2(uint shift, uint value)
{
    clock_enable(rcc_apb2pcenr, 0);
    uint* r = cast(uint*)(afio_base + afio_pcfr2);
    volatileStore(r, (volatileLoad(r) & ~(3u << shift)) | (value << shift));
}

// Runs before the constants and .data exist, so it may only use what .rodata.boot holds. The clock
// comes up first: at 8 MHz the unpack would eat most of a supervisor's timeout.
extern(C) bool ram_init()
{
    import urt.mem : memcpy;
    import urt.zip : uncompress;

    external_wdt_init();
    version (EbyteNB183)
    {
        // Release all eight RS-485 buses before the first console byte, including ports never opened.
        import urt.driver.ch32.gpio : gpio_output_init;
        foreach (i; 0 .. 4)
        {
            gpio_output_init(1 * 16 + 12 + i, false);  // PB12..15
            gpio_output_init(3 * 16 + 8 + i, false);   // PD8..11
        }
    }
    clocks_init();

    const(ubyte)* src = &_data_load;
    size_t length = cast(size_t)&_tdata_end - cast(size_t)&_data_start;
    if (!volatileLoad(&_ram_image_deflated))
    {
        memcpy(&_data_start, src, length);
        return true;
    }
    size_t available = cast(size_t)&_flash_end - cast(size_t)src;
    size_t output_length = void;
    return uncompress(src[0 .. available], (&_data_start)[0 .. length], output_length) && output_length == length;
}

extern(C) void sys_init()
{
    watchdog_latch_cause();
    exception_init();
    irq_init();
    uart_hw_init(console_uart, UartConfig.init);
    uart0_hw_puts("CH32V307: sys_init\r\n");

    mtime_init();
    version (StockFreeRTOS) {} else irq_global_enable();

    uart0_hw_puts("CH32V307: ready\r\n");
}


private:

extern(C) extern __gshared ubyte _data_load, _flash_end, _ram_image_deflated, _data_start, _tdata_end;

enum size_t afio_base  = 0x4001_0000;
enum uint   afio_pcfr2 = 0x1C;

enum size_t exten_ctr = 0x4002_3800;
enum uint   exten_pll_hsi_pre = 1 << 4;

enum uint rcc_ctlr  = 0x00;
enum uint rcc_cfgr0 = 0x04;

enum uint ctlr_pllon  = 1 << 24;
enum uint ctlr_pllrdy = 1 << 25;

enum uint cfgr0_sw_pll  = 2 << 0;
enum uint cfgr0_sws     = 3 << 2;
enum uint cfgr0_sws_pll = 2 << 2;
enum uint cfgr0_pllmul_x12 = 0xA << 18;

// Out of reset CFGR0 is zero: HSI is the source and PLLSRC selects HSI.
void clocks_init()
{
    uint* exten = cast(uint*)exten_ctr;
    volatileStore(exten, volatileLoad(exten) | exten_pll_hsi_pre);

    uint* ctlr = cast(uint*)(rcc_base + rcc_ctlr);
    uint* cfgr0 = cast(uint*)(rcc_base + rcc_cfgr0);
    volatileStore(cfgr0, cfgr0_pllmul_x12);
    volatileStore(ctlr, volatileLoad(ctlr) | ctlr_pllon);
    while (!(volatileLoad(ctlr) & ctlr_pllrdy))
    {}
    volatileStore(cfgr0, cfgr0_pllmul_x12 | cfgr0_sw_pll);
    while ((volatileLoad(cfgr0) & cfgr0_sws) != cfgr0_sws_pll)
    {}
}
