// BK7231N, BK7231T and BK7238: UART1 (the console) and UART2, 128-byte FIFOs. Registers and init order follow the
// Beken SDK, platforms/bk7231n/bk7231n_os/beken378/driver/uart/uart.h and uart_bk.c.
module urt.driver.bk7231.uart;

import core.volatile;

import urt.driver.uart : DriveMode, FlowControl, Parity, StopBits, UartConfig, UartCounters, UartError, UartRxCallback,
    UartRxTiming, UartTxCallback, uart_chars_us, uart_frame_bits, uart_rate_close, uart_rx_chars;
import urt.driver.uart_core : UartPorts, puts_stall_spins;
import urt.driver.bk7231.timer : mtime_freq_hz, timer2_set_periodic;
import urt.driver.gpio : Pull, gpio_set_function;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable;
import urt.mem.page : Page;
import urt.time : MonoTime, getTime, usecs;

nothrow @nogc:

enum num_uarts = 2;
enum uint uart_clock_hz = 26_000_000;
enum uint uart_drive_modes = 1 << DriveMode.interrupt;
enum uint uart_data_bits = 0xF << 5;
enum uint uart_parities = 1 << Parity.none | 1 << Parity.even | 1 << Parity.odd;
enum uint uart_stop_bits = 1 << StopBits.one | 1 << StopBits.two;
enum uint uart_flow_controls = 1 << FlowControl.none | 1 << FlowControl.hardware;
enum bool uart_has_rs485 = false;
enum bool uart_has_pin_select = false;
enum bool uart_reports_rx_gap = false;


// Register offsets (from SDK uart.h)

private enum uint[2] uart_bases = [0x0080_2100, 0x0080_2200];

private enum : uint
{
    REG_CONFIG      = 0x00,  // Baud rate, data bits, parity, stop bits, TX/RX enable
    REG_FIFO_CONFIG = 0x04,  // FIFO thresholds, RX stop detect time
    REG_FIFO_STATUS = 0x08,  // FIFO counts and flags (read-only)
    REG_FIFO_PORT   = 0x0C,  // Data read/write port
    REG_INT_ENABLE  = 0x10,  // Interrupt enable
    REG_INT_STATUS  = 0x14,  // Interrupt status (write 1 to clear)
    REG_FLOW_CONFIG = 0x18,  // Flow control
    REG_WAKE_CONFIG = 0x1C,  // Wakeup configuration
}


// CONFIG register (0x00)

private enum : uint
{
    CFG_TX_ENABLE     = 1 << 0,
    CFG_RX_ENABLE     = 1 << 1,
    CFG_IRDA          = 1 << 2,
    CFG_DATA_LEN_POS  = 3,       // 2 bits: 0=5, 1=6, 2=7, 3=8
    CFG_DATA_LEN_MASK = 0x3 << 3,
    CFG_PARITY_EN     = 1 << 5,
    CFG_PARITY_ODD    = 1 << 6,  // 0=even, 1=odd
    CFG_STOP_LEN_2    = 1 << 7,  // 0=1 stop, 1=2 stop
    CFG_CLK_DIV_POS   = 8,       // 13-bit baud divisor
    CFG_CLK_DIV_MASK  = 0x1FFF << 8,
}


// FIFO_CONFIG register (0x04)

private enum : uint
{
    FIFO_TX_THRESHOLD_POS  = 0,       // 8 bits
    FIFO_TX_THRESHOLD_MASK = 0xFF,
    FIFO_RX_THRESHOLD_POS  = 8,       // 8 bits
    FIFO_RX_THRESHOLD_MASK = 0xFF << 8,
    FIFO_RX_STOP_TIME_POS  = 16,      // 2 bits: 0=32, 1=64, 2=128, 3=256 clks
    FIFO_RX_STOP_TIME_MASK = 0x3 << 16,
}


// FIFO_STATUS register (0x08, read-only)

private enum : uint
{
    STAT_TX_FIFO_COUNT_MASK  = 0xFF,        // bits [7:0]
    STAT_RX_FIFO_COUNT_POS   = 8,
    STAT_RX_FIFO_COUNT_MASK  = 0xFF << 8,   // bits [15:8]
    STAT_TX_FIFO_FULL        = 1 << 16,
    STAT_TX_FIFO_EMPTY       = 1 << 17,
    STAT_RX_FIFO_FULL        = 1 << 18,
    STAT_RX_FIFO_EMPTY       = 1 << 19,
    STAT_RX_FIFO_DOUT_POS    = 8,           // RX byte reads out of FIFO_PORT[15:8]
    STAT_FIFO_WR_READY       = 1 << 20,
    STAT_FIFO_RD_READY       = 1 << 21,
}


// INT_ENABLE (0x10) / INT_STATUS (0x14)
// Same bit layout for both registers.

private enum : uint
{
    INT_TX_FIFO_NEED_WRITE = 1 << 0,
    INT_RX_FIFO_NEED_READ  = 1 << 1,
    INT_RX_FIFO_OVERFLOW   = 1 << 2,
    INT_RX_PARITY_ERR      = 1 << 3,
    INT_RX_STOP_ERR        = 1 << 4,
    INT_TX_STOP_END        = 1 << 5,
    INT_RX_STOP_END        = 1 << 6,
    INT_RXD_WAKEUP         = 1 << 7,

    INT_ALL_ERRORS = INT_RX_FIFO_OVERFLOW | INT_RX_PARITY_ERR | INT_RX_STOP_ERR,
}


// FLOW_CONFIG register (0x18)

private enum : uint
{
    FLOW_LOW_CNT_POS    = 0,         // 8 bits: assert RTS below this count
    FLOW_LOW_CNT_MASK   = 0xFF,
    FLOW_HIGH_CNT_POS   = 8,         // 8 bits: de-assert RTS above this count
    FLOW_HIGH_CNT_MASK  = 0xFF << 8,
    FLOW_CTRL_EN        = 1 << 16,
    FLOW_RTS_POLARITY   = 1 << 17,
    FLOW_CTS_POLARITY   = 1 << 18,
}


private enum uint FIFO_DEPTH = 128;

// SDK defaults (uart.h): TX_FIFO_THRD=0x40, RX_FIFO_THRD=0x30
private enum uint SDK_TX_FIFO_THRESHOLD = 0x40;
private enum uint SDK_RX_STOP_DETECT    = 0;  // 32 clock cycles


// ICU registers for UART clock control
// From SDK icu.h: ICU_PERI_CLK_PWD = ICU_BASE + 2*4

private enum uint ICU_BASE         = 0x0080_2000;
private enum uint ICU_PERI_CLK_PWD = ICU_BASE + 2 * 4;  // 0x0080_2008

// Power-down bits (1=powered down, 0=running)
private enum uint PWD_UART1_CLK = 1 << 0;
private enum uint PWD_UART2_CLK = 1 << 1;


// UART pins are fixed by hardware; perial mode 0 is the only valid value.
private enum ubyte[2] default_tx_pins = [11, 0];   // UART1=GPIO11, UART2=GPIO0
private enum ubyte[2] default_rx_pins = [10, 1];   // UART1=GPIO10, UART2=GPIO1
private enum uint UART_PERIAL_MODE = 0;


private uint reg_read(uint addr)
{
    return volatileLoad(cast(uint*)(cast(size_t)addr));
}

private void reg_write(uint addr, uint val)
{
    volatileStore(cast(uint*)(cast(size_t)addr), val);
}


private bool gpio_setup_uart_pins(uint id, ref const UartConfig cfg)
{
    ubyte tx_pin = cfg.tx_gpio == ubyte.max ? default_tx_pins[id] : cfg.tx_gpio;
    ubyte rx_pin = cfg.rx_gpio == ubyte.max ? default_rx_pins[id] : cfg.rx_gpio;

    if (tx_pin != default_tx_pins[id] || rx_pin != default_rx_pins[id])
        return false;

    gpio_set_function(tx_pin, UART_PERIAL_MODE, Pull.up);
    gpio_set_function(rx_pin, UART_PERIAL_MODE, Pull.up);
    return true;
}


private void icu_uart_clock_enable(uint id)
{
    uint pwd = reg_read(ICU_PERI_CLK_PWD);
    pwd &= ~((id == 0) ? PWD_UART1_CLK : PWD_UART2_CLK);
    reg_write(ICU_PERI_CLK_PWD, pwd);
}

private void icu_uart_clock_disable(uint id)
{
    uint pwd = reg_read(ICU_PERI_CLK_PWD);
    pwd |= (id == 0) ? PWD_UART1_CLK : PWD_UART2_CLK;
    reg_write(ICU_PERI_CLK_PWD, pwd);
}


bool uart_hw_init(uint id, UartConfig cfg)
{
    immutable uint div = divisor(cfg.baud_rate);
    if (!div)
        return false;
    immutable uint base = uart_bases[id];
    icu_uart_clock_enable(id);
    if (!gpio_setup_uart_pins(id, cfg))
        return false;
    version (BK7238) {}
    else reg_write(base + REG_CONFIG, 0);

    // the idle-stop interrupt delivers any sub-threshold tail
    reg_write(base + REG_FIFO_CONFIG,
        (SDK_TX_FIFO_THRESHOLD << FIFO_TX_THRESHOLD_POS)
      | (rx_setting(cfg)       << FIFO_RX_THRESHOLD_POS)
      | (SDK_RX_STOP_DETECT    << FIFO_RX_STOP_TIME_POS));

    uint flow = 0;
    if (cfg.flow_control == FlowControl.hardware)
        flow = FLOW_CTRL_EN | (0x20 << FLOW_LOW_CNT_POS) | (0x60 << FLOW_HIGH_CNT_POS);
    reg_write(base + REG_FLOW_CONFIG, flow);
    reg_write(base + REG_WAKE_CONFIG, 0);
    reg_write(base + REG_INT_ENABLE, 0);
    reg_write(base + REG_INT_STATUS, reg_read(base + REG_INT_STATUS));

    uint config = CFG_TX_ENABLE | CFG_RX_ENABLE;
    config |= ((cfg.data_bits - 5) & 0x3) << CFG_DATA_LEN_POS;
    if (cfg.parity != Parity.none)
    {
        config |= CFG_PARITY_EN;
        if (cfg.parity == Parity.odd)
            config |= CFG_PARITY_ODD;
    }
    if (cfg.stop_bits == StopBits.two)
        config |= CFG_STOP_LEN_2;
    config |= (div - 1) << CFG_CLK_DIV_POS;
    version (BK7238)
    {
        // Keep TX enabled across a line change. Dropping it while a FIFO
        // request is active can discard bytes that GDMA still owns.
        if (reg_read(base + REG_CONFIG) == config)
            return true;
    }
    reg_write(base + REG_CONFIG, config);
    return true;
}

bool uart_hw_open(uint id, ref const UartConfig cfg, UartRxCallback rx_cb, UartTxCallback tx_cb)
{
    if (!_ports.acquire(id, cfg))
        return false;
    // The polled boot console can still be shifting its last log line.
    if (id == 0 && (reg_read(uart_bases[id] + REG_CONFIG) & CFG_TX_ENABLE))
    {
        _char_ticks[id] = cast(uint)usecs(uart_chars_us(UartConfig.init, 1) + 1).ticks;
        _fifo_empty[id] = false;
        for (uint i; i < puts_stall_spins && !tx_idle(id); ++i)
        {}
    }
    if (!uart_hw_init(id, cfg))
    {
        _ports.release(id);
        return false;
    }
    version (BK7238) use_dma[id] = cfg.drive_mode == DriveMode.auto_;
    _ports.start(id, rx_cb, tx_cb, line_timing(id, cfg));
    _fifo_empty[id] = false;
    irq_handler_set(uart_irq[id], &uart_isr);
    irq_line_enable(uart_irq[id]);
    reg_write(uart_bases[id] + REG_INT_ENABLE, INT_RX_FIFO_NEED_READ | INT_RX_STOP_END | INT_ALL_ERRORS);
    return true;
}

void uart_hw_close(uint id)
{
    version (BK7238)
    {
        auto guard = irq_critical();
        cancel_tx(id);
        close_port(id);
    }
    else
        close_port(id);
}

bool uart_hw_send(uint id, Page* chain)
    => _ports.send(id, chain);

size_t uart_hw_write(uint id, const(void)[] data)
    => _ports.write(id, data);

Page* uart_hw_rx_take(uint id)
    => _ports.rx_take(id);

UartRxTiming uart_hw_rx_timing(uint id)
    => _ports.timing(id);

// The RX threshold takes a new value while the UART runs.
// The interrupts the port runs on survive the reprogramming.
bool uart_hw_reconfigure(uint id, ref const UartConfig cfg)
{
    {
        auto guard = irq_critical();
        immutable uint enabled = reg_read(uart_bases[id] + REG_INT_ENABLE);
        if (!uart_hw_init(id, cfg))
            return false;
        version (BK7238) use_dma[id] = cfg.drive_mode == DriveMode.auto_;
        _ports.reconfigure(id, cfg, line_timing(id, cfg));
        reg_write(uart_bases[id] + REG_INT_ENABLE, enabled);
    }
    _ports.kick(id);
    return true;
}

size_t uart_hw_tx_pending(uint id)
    => _ports.tx_pending(id);

UartCounters uart_hw_counters(uint id)
    => _ports.counters(id);

UartError uart_hw_check_errors(uint id)
    => _ports.take_errors(id);

bool uart_hw_tx_done(uint id)
    => !(reg_read(uart_bases[id] + REG_CONFIG) & CFG_TX_ENABLE) || _ports.tx_done(id);

// Blocking output for early boot and fault context on UART1, the console.
void uart0_hw_puts(const(char)[] s)
{
    enum uint base = uart_bases[0];
    size_t i = 0;
    uint spins = 0;
    while (i < s.length && spins < puts_stall_spins)
    {
        if (reg_read(base + REG_FIFO_STATUS) & STAT_FIFO_WR_READY)
        {
            reg_write(base + REG_FIFO_PORT, s[i++]);
            spins = 0;
        }
        else
            ++spins;
    }
}


private:

void close_port(uint id)
{
    immutable uint base = uart_bases[id];
    reg_write(base + REG_INT_ENABLE, 0);
    reg_write(base + REG_CONFIG, reg_read(base + REG_CONFIG) & ~(CFG_TX_ENABLE | CFG_RX_ENABLE));
    _ports.release(id);
    arm_refill();
}

UartRxTiming line_timing(uint id, ref const UartConfig cfg)
{
    _char_ticks[id] = cast(uint)usecs(uart_chars_us(cfg, 1) + 1).ticks;
    _refill_ticks[id] = cast(uint)(ulong(mtime_freq_hz) * (FIFO_DEPTH / 2) * uart_frame_bits(cfg) / cfg.baud_rate);
    return UartRxTiming(uart_chars_us(cfg, rx_threshold(cfg)));
}

// driver/include/intc_pub.h: IRQ_UART1 = 0, IRQ_UART2 = 1
immutable uint[2] uart_irq = [0, 1];

__gshared UartPorts!(num_uarts, 0, tx_idle, tx_fill) _ports;
__gshared uint[num_uarts] _char_ticks, _refill_ticks;
__gshared uint _refill_armed;
__gshared MonoTime[num_uarts] _empty_at;
__gshared bool[num_uarts] _fifo_empty;

// Clocks per bit, rounded; CONFIG holds it less one in 13 bits.
uint divisor(uint baud) pure
{
    immutable ulong d = (ulong(uart_clock_hz) + baud / 2) / baud;
    return d >= 2 && d <= 0x2000 && uart_rate_close(baud, uart_clock_hz, d) ? cast(uint)d : 0;
}

uint rx_threshold(ref const UartConfig cfg) pure
{
    immutable uint chars = uart_rx_chars(cfg);
    version (BK7238)
        if (chars < 5)
            return 5;
    return chars < FIFO_DEPTH / 2 ? chars : FIFO_DEPTH / 2;
}

uint rx_setting(ref const UartConfig cfg) pure
{
    // On BK7238 the RX interrupt asserts at the programmed count plus four bytes. Zero stalls the port on open.
    version (BK7238)
        return rx_threshold(cfg) - 4;
    else
        return rx_threshold(cfg);
}

version (BK7238)
{
    // Channels 0 and 1 serve UART1 and UART2. Only the finish interrupt
    // advances the queue. A change of line settings keeps the current
    // transfer running and the next block uses the new drive mode.
    // A disabled channel need not have retired its last SRAM read, so
    // never give it a recyclable page address. One FIFO per port suffices.
    __gshared uint[FIFO_DEPTH / uint.sizeof][num_uarts] dma_source;
    enum uint gdma = 0x0080_9000;
    enum uint dma_status = gdma + 0xE0;
    enum uint dma_irq = 15;
    __gshared uint[num_uarts] dma_length;
    __gshared bool[num_uarts] use_dma;

    bool start_tx(uint id, const(ubyte)[] bytes)
    {
        if (!use_dma[id] || bytes.length < FIFO_DEPTH)
            return false;
        // BK7238 needs aligned word reads even for byte-wide UART writes.
        auto block = cast(ubyte[])dma_source[id][];
        block[] = bytes[0 .. FIFO_DEPTH];
        immutable address = cast(uint)block.ptr;
        immutable channel = gdma + id * 32;
        reg_write(ICU_PERI_CLK_PWD, reg_read(ICU_PERI_CLK_PWD) & ~(1u << 15));
        irq_handler_set(dma_irq, &dma_isr);
        irq_line_enable(dma_irq);
        reg_write(dma_status, 1u << id);
        reg_write(channel + 4, uart_bases[id] + REG_FIFO_PORT);
        reg_write(channel + 8, address);
        reg_write(channel + 28, (4 + id) << 4);
        dma_length[id] = FIFO_DEPTH;
        _fifo_empty[id] = false;
        enum uint word_reads = 2 << 4, increment_source = 1 << 8, finish_irq = 2, enable = 1;
        reg_write(channel, ((FIFO_DEPTH - 1) << 16) | word_reads | increment_source | finish_irq | enable);
        return true;
    }

    void cancel_tx(uint id)
    {
        if (!dma_length[id])
            return;
        immutable channel = gdma + id * 32;
        reg_write(channel, 0);
        // Stop requests before clearing the finish latch and closing TX.
        foreach (i; 0 .. 1024)
            if (!(reg_read(channel) & 1))
                break;
        if (reg_read(channel) & 1)
            assert(0, "BK7238 UART DMA did not stop");
        reg_write(dma_status, 1u << id);
        dma_length[id] = 0;
    }

    void dma_isr(uint)
    {
        immutable pending = reg_read(dma_status) & 3;
        reg_write(dma_status, pending);
        foreach (id; 0 .. num_uarts)
        {
            if ((pending & (1u << id)) && dma_length[id])
            {
                immutable n = dma_length[id];
                dma_length[id] = 0;
                _ports.tx_advance(id, n);
                tx_fill(id);
            }
        }
    }
}

// TX_FIFO_NEED_WRITE never fires on this part, as the vendor's busy-wait in uart_write_byte suggests, so Timer2
// refills the FIFO every half FIFO's worth of line time while either port has pages queued.
// Caller holds interrupts off, or runs in the ISR.
void tx_fill(uint id)
{
    version (BK7238)
        if (dma_length[id])
            return;
    immutable uint base = uart_bases[id];
    while (reg_read(base + REG_FIFO_STATUS) & STAT_FIFO_WR_READY)
    {
        const(ubyte)[] bytes = _ports.tx_bytes(id);
        if (!bytes.length)
            break;
        version (BK7238)
            if (start_tx(id, bytes))
                break;
        size_t n;
        while (n < bytes.length && (reg_read(base + REG_FIFO_STATUS) & STAT_FIFO_WR_READY))
            reg_write(base + REG_FIFO_PORT, bytes[n++]);
        _fifo_empty[id] = false;
        _ports.tx_advance(id, n);
    }
    arm_refill();
}

// The fastest refill any port with pages queued needs, or stopped when none waits.
void arm_refill()
{
    uint period = 0;
    foreach (i; 0 .. num_uarts)
    {
        version (BK7238)
            if (dma_length[i])
                continue;
        if (_ports.tx_queued(i) && (!period || _refill_ticks[i] < period))
            period = _refill_ticks[i];
    }
    if (period == _refill_armed)
        return;
    _refill_armed = period;
    timer2_set_periodic(period, period ? &refill : null);
}

void refill()
{
    foreach (i; 0 .. num_uarts)
    {
        if (_ports.tx_queued(i))
            tx_fill(i);
    }
}

// Nothing shows the character still shifting, so the FIFO must have stood empty for a character time.
bool tx_idle(uint id)
{
    if (!(reg_read(uart_bases[id] + REG_FIFO_STATUS) & STAT_TX_FIFO_EMPTY))
    {
        _fifo_empty[id] = false;
        return false;
    }
    immutable now = getTime();
    if (!_fifo_empty[id])
    {
        _fifo_empty[id] = true;
        _empty_at[id] = now;
    }
    return (now - _empty_at[id]).ticks >= _char_ticks[id];
}

// overflow, parity and stop-bit errors, INT_STATUS bits 2-4
static immutable UartError[8] int_errors = () {
    UartError[8] t;
    foreach (i; 0 .. 8)
        t[i] = cast(UartError)((i & 1 ? UartError.overrun : 0) | (i & 2 ? UartError.parity : 0) | (i & 4 ? UartError.framing : 0));
    return t;
}();

void uart_isr(uint irq)
{
    immutable uint id = irq == uart_irq[1] ? 1 : 0;
    immutable uint base = uart_bases[id];

    immutable uint status = reg_read(base + REG_INT_STATUS);
    reg_write(base + REG_INT_STATUS, status);
    if (status & INT_ALL_ERRORS)
        _ports.error(id, int_errors[(status & INT_ALL_ERRORS) >> 2]);
    bool read;
    while (reg_read(base + REG_FIFO_STATUS) & STAT_FIFO_RD_READY)
    {
        _ports.receive(id, cast(ubyte)(reg_read(base + REG_FIFO_PORT) >> STAT_RX_FIFO_DOUT_POS));
        read = true;
    }
    if (status & INT_RX_STOP_END)
        _ports.gap(id);
    if (read || (status & (INT_RX_STOP_END | INT_ALL_ERRORS)))
        _ports.notify(id);
}


unittest
{
    version (BK7238)
    {
        UartConfig cfg;
        assert(rx_setting(cfg) == 1 && rx_threshold(cfg) == 5);
        cfg.rx_latency_us = 1400;
        assert(rx_setting(cfg) == 12 && rx_threshold(cfg) == 16);
        cfg.rx_latency_us = 10_000;
        assert(rx_setting(cfg) == 60 && rx_threshold(cfg) == 64);
    }
    assert(divisor(115_200) == 226, "115200 from 26 MHz");
    assert(!divisor(1200) && divisor(3200) == 8125, "the 13-bit divisor floors the rate near 3.2 kbaud");
}
