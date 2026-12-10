// SDMMC1 (the F4's SDIO) on its fixed pads, all AF12: CK PC12, CMD PD2, D0-D3 PC8-PC11, D4-D5 PB8-PB9, D6-D7 PC6-PC7.
// F4 and F7 move data on DMA2 stream 3 under the controller's flow control, and time an R1b busy by sampling D0.
// H7 moves data on the controller's IDMA, which reaches AXI SRAM, the default heap, but not DTCM or the SRAM1-3 behind
// MemFlags.dma. F7 and H7 buffers are cache-maintained, so they take whole cache lines.
module urt.driver.stm32.sdmmc;

import urt.driver.gpio : Pull;
import urt.driver.irq : irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.sdmmc : SdmmcBusWidth, SdmmcCallbackContext, SdmmcCommand, SdmmcError, SdmmcHost, SdmmcHostConfig, SdmmcOperation, SdmmcResponse,
    block_size_log2, sdmmc_complete;
import urt.driver.stm32 : clock_enable, reg_read, reg_rmw, reg_write;
import urt.driver.stm32.gpio : gpio_release, gpio_set_function;
import urt.result : Result, InternalResult;

version (STM32H7) {} else
{
    import urt.driver.stm32 : rcc_apb2enr;
    import urt.driver.stm32.gpio : gpio_input_read;
    import urt.driver.timer : TimerRequest, mtime_read, oneshot_set;
    import urt.time : usecs;
}

nothrow @nogc:


enum uint num_sdmmc = 1;

version (STM32F4) enum size_t sdmmc_buffer_alignment = 16;
else              enum size_t sdmmc_buffer_alignment = 32;

uint sdmmc_count() => num_sdmmc;

bool sdmmc_hw_open(ref SdmmcHost host, uint port, ref const SdmmcHostConfig config)
{
    if (_wired || !pin_ok(config.clk_gpio, pin_ck) || !pin_ok(config.cmd_gpio, pin_cmd))
        return false;
    foreach (i; 0 .. config.bus_width)
    {
        if (!pin_ok(config.data_gpio[i], pin_data[i]))
            return false;
    }

    version (STM32H7)
        clock_enable(rcc_ahb3enr, 16);
    else
    {
        clock_enable(rcc_apb2enr, 11);
        clock_enable(rcc_ahb1enr, 22);
    }
    _wired = config.bus_width;
    gpio_set_function(pin_ck, af);
    gpio_set_function(pin_cmd, af, Pull.up);
    foreach (i; 0 .. _wired)
        gpio_set_function(pin_data[i], af, Pull.up);

    reg_write(base + maskr, 0);
    reg_write(base + icr, icr_all);
    reg_write(base + clkcr, clkcr_base | clock_divider(config.frequency));
    settle();
    reg_write(base + power, 3);
    settle();
    version (STM32H7) {} else
        reg_write(base + clkcr, reg_read(base + clkcr) | clkcr_clken);

    irq_handler_set(sdmmc_irq, &sdmmc_isr);
    irq_line_enable(sdmmc_irq);
    version (STM32H7) {} else
    {
        irq_handler_set(dma_irq, &dma_isr);
        irq_line_enable(dma_irq);
    }
    return true;
}

void sdmmc_hw_close(ref SdmmcHost host)
{
    irq_line_disable(sdmmc_irq);
    version (STM32H7) {} else
    {
        irq_line_disable(dma_irq);
        dma_stop();
    }
    reg_write(base + maskr, 0);
    reg_write(base + power, 0);
    gpio_release(pin_ck);
    gpio_release(pin_cmd);
    foreach (i; 0 .. _wired)
        gpio_release(pin_data[i]);
    _wired = 0;
}

Result sdmmc_hw_set_clock(ref SdmmcHost host, uint frequency)
{
    reg_rmw(base + clkcr, clkcr_divider_mask, clock_divider(frequency));
    settle();
    return Result.success;
}

Result sdmmc_hw_set_bus_width(ref SdmmcHost host, SdmmcBusWidth width)
{
    immutable uint field = width == SdmmcBusWidth.eight ? 2 : width == SdmmcBusWidth.four ? 1 : 0;
    reg_rmw(base + clkcr, 3 << clkcr_widbus_shift, field << clkcr_widbus_shift);
    settle();
    return Result.success;
}

Result sdmmc_hw_submit(ref SdmmcHost host, ref SdmmcOperation operation, ref const SdmmcCommand command)
{
    if (command.block_size > max_block_size || command.write_data.length + command.read_data.length > max_length)
        return InternalResult.invalid_parameter;

    _t.operation = &operation;
    _t.read = command.read_data.length != 0;
    _t.buffer = _t.read ? command.read_data.ptr : command.write_data.ptr;
    _t.length = command.write_data.length + command.read_data.length;
    _t.response_type = command.response;
    _t.stop = _t.length != 0 && (command.index == 18 || command.index == 25);
    _t.error = SdmmcError.none;
    _t.data_end = false;
    _t.response = 0;
    version (STM32H7) {} else
    {
        _t.dma_done = false;
        _t.busy_deadline = mtime_read() + command.timeout.ticks;
    }

    immutable ulong cycles = ulong(_clock_hz) * command.timeout.as!"msecs" / 1000;
    reg_write(base + dtimer, cycles == 0 ? 1 : cycles > uint.max ? uint.max : cast(uint)cycles);
    reg_write(base + icr, icr_all);
    uint cmd = command.index | response_bits(command.response) | cmdr_cpsmen;
    if (_t.length)
    {
        immutable uint control = (_t.read ? dctrl_dtdir : 0) | block_size_log2(command.block_size) << 4;
        reg_write(base + dlen, cast(uint)_t.length);
        version (STM32F4) {} else
            dcache_lines(_t.read ? scb_dcimvac : scb_dccmvac);
        version (STM32H7)
        {
            reg_write(base + idmabase0, address(_t.buffer));
            reg_write(base + idmactrl, 1);
            reg_write(base + dctrl, control);
            cmd |= cmdr_cmdtrans;
        }
        else
        {
            _control = control | dctrl_dmaen | dctrl_dten;
            dma_start();
            if (_t.read)
                reg_write(base + dctrl, _control);
        }
    }

    _t.phase = Phase.command;
    reg_write(base + maskr, st_command);
    reg_write(base + argr, command.argument);
    reg_write(base + cmdr, cmd);
    return Result.success;
}


private:

enum Phase : ubyte
{
    idle,
    command,
    data,
    stop,
    busy,
}

struct Transfer
{
    version (STM32H7) {} else
        ulong busy_deadline;
    SdmmcOperation* operation;
    const(void)* buffer;
    size_t length;
    uint[4] response;
    Phase phase;
    SdmmcResponse response_type;
    SdmmcError error;
    bool read;
    bool stop;
    bool data_end;
    version (STM32H7) {} else
        bool dma_done;
}

__gshared Transfer _t;
__gshared uint _clock_hz;
__gshared ubyte _wired;

enum ubyte af = 12;
enum ubyte pin_ck = 2 * 16 + 12;
enum ubyte pin_cmd = 3 * 16 + 2;
static immutable ubyte[8] pin_data = [ 2 * 16 + 8, 2 * 16 + 9, 2 * 16 + 10, 2 * 16 + 11, 1 * 16 + 8, 1 * 16 + 9, 2 * 16 + 6, 2 * 16 + 7 ];

enum uint sdmmc_irq = 49;

enum uint power = 0x00, clkcr = 0x04, argr = 0x08, cmdr = 0x0C, resp1 = 0x14, dtimer = 0x24, dlen = 0x28, dctrl = 0x2C, star = 0x34, icr = 0x38,
    maskr = 0x3C, fifo = 0x80;

enum uint st_ccrcfail = 1 << 0, st_dcrcfail = 1 << 1, st_ctimeout = 1 << 2, st_dtimeout = 1 << 3, st_txunderr = 1 << 4, st_rxoverr = 1 << 5,
    st_cmdrend = 1 << 6, st_cmdsent = 1 << 7, st_dataend = 1 << 8;
enum uint st_command = st_ccrcfail | st_ctimeout | st_cmdrend | st_cmdsent;

enum uint dctrl_dten = 1 << 0, dctrl_dtdir = 1 << 1;
enum uint max_block_size = 1 << 14, max_length = (1 << 25) - 1;

version (STM32H7)
{
    // pll1_q, the reset choice of RCC_D1CCIPR.SDMMCSEL.
    enum uint kernel_hz = 100_000_000;
    enum ulong base = 0x5200_7000;
    enum uint rcc_ahb3enr = 0xD4;
    enum uint idmactrl = 0x50, idmabase0 = 0x58;

    enum uint st_dpsmact = 1 << 12, st_busyd0 = 1 << 20, st_busyd0end = 1 << 21, st_idmate = 1 << 27;
    enum uint st_data = st_dcrcfail | st_dtimeout | st_txunderr | st_rxoverr | st_dataend | st_idmate;
    enum uint icr_all = 0x1FE0_0FFF;

    enum uint cmdr_cmdtrans = 1 << 6, cmdr_cmdstop = 1 << 7, cmdr_cpsmen = 1 << 12;
    enum uint waitresp_shift = 8;

    enum uint clkcr_divider_mask = 0x3FF;
    enum uint clkcr_widbus_shift = 14;
    enum uint clkcr_base = 1 << 17;     // HWFC_EN
}
else
{
    // PLL48CLK, the reset choice on F7 as on F4.
    enum uint kernel_hz = 48_000_000;
    enum ulong base = 0x4001_2C00;
    enum uint rcc_ahb1enr = 0x30;

    version (STM32F4)
        enum uint st_stbiterr = 1 << 9;
    else
        enum uint st_stbiterr = 0;
    enum uint st_data = st_dcrcfail | st_dtimeout | st_txunderr | st_rxoverr | st_stbiterr | st_dataend;
    enum uint icr_all = 0x0000_05FF;

    enum uint cmdr_cmdtrans = 0, cmdr_cmdstop = 0, cmdr_cpsmen = 1 << 10;
    enum uint waitresp_shift = 6;

    enum uint clkcr_clken = 1 << 8, clkcr_bypass = 1 << 10;
    enum uint clkcr_divider_mask = 0xFF | clkcr_bypass;
    enum uint clkcr_widbus_shift = 11;
    enum uint clkcr_base = 0;

    enum uint dctrl_dmaen = 1 << 3;

    // DMA2 stream 3, channel 4.
    enum uint dma_irq = 59;
    enum ulong dma2 = 0x4002_6400;
    enum uint dma_lisr = 0x00, dma_lifcr = 0x08;
    enum ulong stream = dma2 + 0x10 + 0x18 * 3;
    enum uint s_cr = 0x00, s_par = 0x08, s_m0ar = 0x0C, s_fcr = 0x14;
    enum uint stream_flags_shift = 22;
    enum uint dma_teif = 1 << 3, dma_tcif = 1 << 5, dma_all = 0x3D;
    enum uint s_cr_en = 1 << 0;
    enum uint s_cr_config = 4 << 25 | 1 << 23 | 1 << 21 | 2 << 13 | 2 << 11 | 1 << 10 | 1 << 5 | 1 << 4 | 1 << 2;    // CHSEL 4, INCR4 bursts, words, MINC, PFCTRL, TCIE, TEIE
    enum uint s_cr_m2p = 1 << 6;
    enum uint s_fcr_config = 1 << 2 | 3;    // FIFO mode, full threshold

    __gshared uint _control;
    __gshared TimerRequest _busy_timer;

    enum uint busy_poll_us = 500;
}

bool pin_ok(ubyte requested, ubyte pad)
    => requested == ubyte.max || requested == pad;

uint address(const(void)* p)
    => cast(uint)cast(size_t)p;

// Writes to POWER and CLKCR take a few kernel and bus clocks to land before the next.
void settle()
{
    foreach (i; 0 .. 8)
        reg_read(base + power);
}

uint clock_divider(uint frequency)
{
    version (STM32H7)
    {
        immutable uint div = frequency >= kernel_hz ? 0 : (kernel_hz + 2 * frequency - 1) / (2 * frequency);
        immutable uint field = div > clkcr_divider_mask ? clkcr_divider_mask : div;
        _clock_hz = field ? kernel_hz / (2 * field) : kernel_hz;
        return field;
    }
    else
    {
        if (frequency >= kernel_hz)
        {
            _clock_hz = kernel_hz;
            return clkcr_bypass;
        }
        immutable uint div = (kernel_hz + frequency - 1) / frequency;
        immutable uint field = div < 2 ? 0 : div - 2 > 0xFF ? 0xFF : div - 2;
        _clock_hz = kernel_hz / (field + 2);
        return field;
    }
}

uint response_bits(SdmmcResponse response)
{
    final switch (response)
    {
        case SdmmcResponse.none:
            return 0;
        case SdmmcResponse.r2:
            return 3 << waitresp_shift;
        case SdmmcResponse.r3:
            version (STM32H7)
                return 2 << waitresp_shift;
            else
                return 1 << waitresp_shift;
        case SdmmcResponse.r1, SdmmcResponse.r1b, SdmmcResponse.r6, SdmmcResponse.r7:
            return 1 << waitresp_shift;
    }
}

// F4 and F7 check the CRC of every short response and flag R3's all-ones field as a failure.
SdmmcError command_error(uint status)
{
    if (status & st_ctimeout)
        return SdmmcError.timeout;
    if ((status & st_ccrcfail) && _t.response_type != SdmmcResponse.r3)
        return SdmmcError.crc;
    return SdmmcError.none;
}

SdmmcError data_error(uint status)
{
    if (status & st_dtimeout)
        return SdmmcError.timeout;
    if (status & st_dcrcfail)
        return SdmmcError.crc;
    return SdmmcError.bus;
}

// Data and busy events stay masked until the response is in; any that latched before then fire on unmasking.
void sdmmc_isr(uint)
{
    immutable uint status = reg_read(base + star) & reg_read(base + maskr);
    reg_write(base + icr, status);

    final switch (_t.phase)
    {
        case Phase.idle:
            return;
        case Phase.command:
            if (status & st_command)
                command_done(status);
            return;
        case Phase.data:
            if (status & (st_data & ~st_dataend))
                return data_failed(data_error(status));
            if (status & st_dataend)
            {
                _t.data_end = true;
                data_check();
            }
            return;
        case Phase.stop:
            if (status & st_command)
                finish(_t.error != SdmmcError.none ? _t.error : command_error(status));
            return;
        case Phase.busy:
            version (STM32H7)
            {
                if (status & st_dtimeout)
                    finish(SdmmcError.timeout);
                else if (status & st_busyd0end)
                    finish(SdmmcError.none);
            }
            return;
    }
}

void command_done(uint status)
{
    immutable SdmmcError error = command_error(status);
    if (error != SdmmcError.none)
    {
        if (_t.length)
            return data_failed(error);
        return finish(error);
    }
    if (_t.response_type == SdmmcResponse.r2)
    {
        foreach (i; 0 .. 4)
            _t.response[3 - i] = reg_read(base + resp1 + 4 * i);
    }
    else if (_t.response_type != SdmmcResponse.none)
        _t.response[0] = reg_read(base + resp1);

    if (_t.length)
    {
        version (STM32H7) {} else
        {
            if (!_t.read)
                reg_write(base + dctrl, _control);
        }
        _t.phase = Phase.data;
        reg_write(base + maskr, st_data);
    }
    else if (_t.response_type == SdmmcResponse.r1b)
        busy_start();
    else
        finish(SdmmcError.none);
}

void data_check()
{
    version (STM32H7)
        immutable bool drained = true;
    else
        immutable bool drained = !_t.read || _t.dma_done;
    if (!_t.data_end || !drained)
        return;
    data_stop();
    if (_t.stop)
        return send_stop();
    finish(SdmmcError.none);
}

void data_failed(SdmmcError error)
{
    _t.error = error;
    version (STM32H7)
        immutable bool abort = _t.stop || (reg_read(base + star) & st_dpsmact);
    else
        immutable bool abort = _t.stop;
    data_stop();
    if (abort)
        return send_stop();
    finish(error);
}

void data_stop()
{
    version (STM32H7)
        reg_write(base + idmactrl, 0);
    else
        dma_stop();
    reg_write(base + dctrl, 0);
}

void send_stop()
{
    _t.phase = Phase.stop;
    reg_write(base + maskr, st_command);
    reg_write(base + argr, 0);
    reg_write(base + cmdr, 12 | response_bits(SdmmcResponse.r1b) | cmdr_cmdstop | cmdr_cpsmen);
}

void busy_start()
{
    version (STM32H7)
        immutable bool busy = (reg_read(base + star) & st_busyd0) != 0;
    else
        immutable bool busy = !gpio_input_read(pin_data[0]);
    if (!busy)
        return finish(SdmmcError.none);
    _t.phase = Phase.busy;
    version (STM32H7)
        reg_write(base + maskr, st_busyd0end | st_dtimeout);
    else
    {
        reg_write(base + maskr, 0);
        oneshot_set(_busy_timer, mtime_read() + busy_poll_us.usecs.ticks, &busy_poll_fired);
    }
}

void finish(SdmmcError error)
{
    reg_write(base + maskr, 0);
    _t.phase = Phase.idle;
    version (STM32F4) {} else
    {
        if (_t.read)
            dcache_lines(scb_dcimvac);
    }
    SdmmcOperation* operation = _t.operation;
    _t.operation = null;
    sdmmc_complete(*operation, error, _t.response, SdmmcCallbackContext.interrupt);
}

version (STM32H7) {} else
{
    void busy_poll_fired(void*)
    {
        if (_t.phase != Phase.busy)
            return;
        if (gpio_input_read(pin_data[0]))
            return finish(SdmmcError.none);
        immutable ulong now = mtime_read();
        if (now >= _t.busy_deadline)
            return finish(SdmmcError.timeout);
        oneshot_set(_busy_timer, now + busy_poll_us.usecs.ticks, &busy_poll_fired);
    }

    void dma_start()
    {
        dma_stop();
        reg_write(stream + s_par, cast(uint)(base + fifo));
        reg_write(stream + s_m0ar, address(_t.buffer));
        reg_write(stream + s_fcr, s_fcr_config);
        reg_write(stream + s_cr, s_cr_config | (_t.read ? 0 : s_cr_m2p));
        reg_write(stream + s_cr, s_cr_config | (_t.read ? 0 : s_cr_m2p) | s_cr_en);
    }

    void dma_stop()
    {
        reg_write(stream + s_cr, 0);
        while (reg_read(stream + s_cr) & s_cr_en)
        {}
        reg_write(dma2 + dma_lifcr, dma_all << stream_flags_shift);
    }

    void dma_isr(uint)
    {
        immutable uint flags = reg_read(dma2 + dma_lisr) >> stream_flags_shift & dma_all;
        reg_write(dma2 + dma_lifcr, flags << stream_flags_shift);
        if (flags & dma_tcif)
            _t.dma_done = true;
        if (_t.phase != Phase.data)
            return;
        if (flags & dma_teif)
            return data_failed(SdmmcError.bus);
        data_check();
    }
}

version (STM32F4) {} else
{
    enum ulong scb_dcimvac = 0xE000_EF5C, scb_dccmvac = 0xE000_EF68;

    void dcache_lines(ulong operation)
    {
        immutable size_t first = cast(size_t)_t.buffer & ~(sdmmc_buffer_alignment - 1);
        immutable size_t end = cast(size_t)_t.buffer + _t.length;
        asm @nogc nothrow { "dsb sy" ::: "memory"; }
        for (size_t line = first; line < end; line += sdmmc_buffer_alignment)
            reg_write(operation, cast(uint)line);
        asm @nogc nothrow { "dsb sy"; "isb" ::: "memory"; }
    }
}
