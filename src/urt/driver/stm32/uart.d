// F4 and the CH32 have the SR/DR register layout, F7 and H7 the ISR/RDR/TDR one; status bit positions agree.
// Port n is the (n+1)th U(S)ART: 0 = USART1, 5 = USART6, 6 = UART7; on H7, port 8 is LPUART1.
module urt.driver.stm32.uart;

import urt.driver.gpio : Pull;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
version (CH32)
{
    import urt.driver.ch32 : afio_remap2, clock_enable, pclk1_hz, pclk2_hz, rcc_apb1enr = rcc_apb1pcenr, rcc_apb2enr = rcc_apb2pcenr;
    import core.volatile : volatileLoad, volatileStore;

    import urt.driver.ch32.dma;
    import urt.driver.ch32.timer : mtime_freq_hz, mtime_read, oneshot_ack, oneshot_init, oneshot_start;
    import urt.driver.uart : uart_frame_bits;
    import urt.driver.ch32.gpio : gpio_input_init, gpio_output_init, gpio_output_set, gpio_set_function, num_gpio;
}
else
{
    import urt.driver.stm32 : clock_enable, pclk1_hz, pclk2_hz, rcc_apb1enr, rcc_apb2enr, reg_read, reg_write;
    import urt.driver.stm32.gpio : gpio_set_function;
}
import urt.driver.uart : DriveMode, FlowControl, Parity, StopBits, UartConfig, UartCounters, UartError, UartRxCallback,
    UartRxTiming, UartTxCallback, uart_chars_us, uart_rate_close, uart_rx_chars, uart_rx_gap_bits;
import urt.driver.uart_core : UartPorts, puts_stall_spins, rx_tag_size;
import urt.mem.page : Page;

nothrow @nogc:

version (STM32F4)      enum uint num_uarts = 6;
else version (STM32H7) enum uint num_uarts = 9;
else                   enum uint num_uarts = 8;

version (EbyteNB183) enum uint console_uart = 3;

enum uint uart_drive_modes = 1 << DriveMode.interrupt;
enum uint uart_data_bits = 1 << 8;
enum uint uart_parities = 1 << Parity.none | 1 << Parity.even | 1 << Parity.odd;
enum uint uart_stop_bits = 0xF;
enum uint uart_flow_controls = 1 << FlowControl.none | 1 << FlowControl.hardware;
version (CH32) enum bool uart_has_rs485 = true;
else           enum bool uart_has_rs485 = !legacy_usart;
enum bool uart_has_pin_select = true;

// Refuses what the port cannot do, before it touches the hardware: a pin that does not carry the signal asked of
// it, a rate its divider cannot hold.
bool uart_hw_init(uint id, UartConfig cfg)
{
    immutable uint tx = cfg.tx_gpio != ubyte.max ? cfg.tx_gpio : default_tx[id];
    immutable uint rx = cfg.rx_gpio != ubyte.max ? cfg.rx_gpio : default_rx[id];
    immutable bool flow = cfg.flow_control == FlowControl.hardware;
    immutable ubyte tx_af = route_af(id, Signal.tx, tx);
    immutable ubyte rx_af = route_af(id, Signal.rx, rx);
    immutable ubyte rts_af = flow ? route_af(id, Signal.rts, cfg.rts_gpio) : 0;
    immutable ubyte cts_af = flow ? route_af(id, Signal.cts, cfg.cts_gpio) : 0;
    version (CH32)
        immutable ubyte de_af = cfg.rs485.enabled && cfg.rs485.de_gpio >= num_gpio ? ubyte.max : 0;
    else
        immutable ubyte de_af = cfg.rs485.enabled ? route_af(id, Signal.rts, cfg.rs485.de_gpio) : 0;
    if (tx_af == ubyte.max || rx_af == ubyte.max || rts_af == ubyte.max || cts_af == ubyte.max || de_af == ubyte.max)
        return false;

    uint presc, div;
    ulong de_unit_hz = 16 * ulong(cfg.baud_rate);
    static if (has_lpuart)
    {
        if (id == lpuart)
        {
            if (!lpuart_divider(pclk4_hz, cfg.baud_rate, presc, div))
                return false;
            de_unit_hz = div >> 11 ? pclk4_hz / lpuart_prescalers[presc] / (div >> 11) : 0;
        }
        else if (!usart_divider(fck(id), cfg.baud_rate, div))
            return false;
    }
    else if (!usart_divider(fck(id), cfg.baud_rate, div))
        return false;

    if (cfg.rs485.enabled)
    {
        version (CH32)
        {
            if (cfg.rs485.de_assert_us || cfg.rs485.de_deassert_us || cfg.rs485.turnaround_us)
                return false;
        }
        else if (!uart_has_rs485 || cfg.rs485.turnaround_us || !de_unit_hz)
            return false;
    }

    version (CH32)
    {
        if (rx_af != tx_af || (flow && (rts_af != tx_af || cts_af != tx_af)))
            return false;
        if (id >= first_remap2_port)
            afio_remap2(16 + 2 * (id - first_remap2_port), tx_af);
    }

    immutable base = uart_base[id];
    clock_enable(clock_reg[id], clock_bit[id]);
    output_function(tx, tx_af);
    input_function(rx, rx_af);
    reg_write(base + cr1, 0);

    uint c1 = cr1_ue | cr1_te | cr1_re;
    if (cfg.parity != Parity.none)
    {
        c1 |= cr1_pce | cr1_m;          // 8 data bits plus parity is a 9-bit word
        if (cfg.parity == Parity.odd)
            c1 |= cr1_ps;
    }

    static immutable ubyte[StopBits.max + 1] stop_field = [ 1, 0, 3, 2 ];
    uint c2 = stop_field[cfg.stop_bits] << 12;

    uint c3 = 0;
    if (flow)
    {
        output_function(cfg.rts_gpio, rts_af);
        input_function(cfg.cts_gpio, cts_af);
        c3 |= cr3_rtse | cr3_ctse;
    }

    static if (has_lpuart)
    {
        if (id == lpuart)
            reg_write(base + lpuart_presc, presc);
    }
    reg_write(base + brr, div);

    version (CH32)
    {
        _de[id] = SoftDe(cfg.rs485.enabled, cfg.rs485.de_active_high, false, cfg.rs485.de_gpio);
        if (cfg.rs485.enabled)
            gpio_output_init(cfg.rs485.de_gpio, !cfg.rs485.de_active_high);
    }
    else static if (!legacy_usart)
    {
        if (cfg.rs485.enabled)
        {
            gpio_set_function(cfg.rs485.de_gpio, de_af);
            c3 |= cr3_dem | (cfg.rs485.de_active_high ? 0 : cr3_dep);
            c1 |= de_time(cfg.rs485.de_assert_us, de_unit_hz) << 21 | de_time(cfg.rs485.de_deassert_us, de_unit_hz) << 16;
        }
        if (has_receiver_timeout(id))
        {
            reg_write(base + rtor, uart_rx_gap_bits(cfg));
            c2 |= cr2_rtoen;
        }
    }
    static if (has_fifo)
    {
        c1 |= cr1_fifoen;
        c3 |= rx_level(uart_rx_chars(cfg)) << 25 | tx_level_half << 29;
    }

    reg_write(base + cr2, c2);
    reg_write(base + cr3, c3);
    reg_write(base + cr1, c1 & ~cr1_ue);        // FIFOEN and DEAT/DEDT take only while the USART is disabled
    reg_write(base + cr1, c1);
    return true;
}

version (UartBench) void uart_loopback(uint id)
{
    reg_write(uart_base[id] + cr3, reg_read(uart_base[id] + cr3) | 1 << 3);
}

bool uart_hw_open(uint id, ref const UartConfig cfg, UartRxCallback rx_cb, UartTxCallback tx_cb)
{
    if (!_ports.acquire(id, cfg))
        return false;
    if (!uart_hw_init(id, cfg))
    {
        _ports.release(id);
        return false;
    }
    static if (has_dma)
    {
        if (!rx_ring_open(id, cfg.rx_headroom))
        {
            reg_write(uart_base[id] + cr1, 0);
            _ports.release(id);
            return false;
        }
    }
    else static if (!has_fifo)
        _rx_count[id] = 0;
    _ports.start(id, rx_cb, tx_cb, rx_timing(id, cfg));
    irq_handler_set(uart_irq[id], &uart_isr);
    irq_line_enable(uart_irq[id]);
    static if (has_dma)
    {
        immutable ubyte[2] channels = [rx_dma[id], tx_dma[id]];
        foreach (channel; channels)
        {
            irq_handler_set(dma_irq(channel), &dma_isr);
            irq_line_enable(dma_irq(channel));
        }
        if (!_gap_timer_ready)
        {
            oneshot_init(&gap_isr);
            _gap_timer_ready = true;
        }
    }
    arm(id);
    return true;
}

bool uart_hw_reconfigure(uint id, ref const UartConfig cfg)
{
    {
        auto guard = irq_critical();
        static if (has_dma)
        {
            if (cfg.rx_headroom != _rx_ring[id].page.headroom)
                return false;
            tx_abort(id);
            rx_deliver(id);
        }
        if (!uart_hw_init(id, cfg))
        {
            static if (has_dma)
                tx_fill(id);
            return false;
        }
        static if (!has_fifo && !has_dma)
            _rx_count[id] = 0;
        _ports.reconfigure(id, cfg, rx_timing(id, cfg));
        arm(id);
    }
    _ports.kick(id);
    return true;
}

void uart_hw_close(uint id)
{
    irq_line_disable(uart_irq[id]);
    static if (has_dma)
    {
        immutable ubyte[2] channels = [rx_dma[id], tx_dma[id]];
        foreach (channel; channels)
        {
            irq_line_disable(dma_irq(channel));
            dma_stop(channel);
        }
        _tx_length[id] = 0;
        page_free(_rx_ring[id].page);
        _rx_ring[id] = RxRing.init;
    }
    reg_write(uart_base[id] + cr1, 0);
    reg_write(uart_base[id] + cr3, 0);
    version (CH32)
        drive_enable(id, false);
    _ports.release(id);
}

bool uart_hw_send(uint id, Page* chain)
    => _ports.send(id, chain);

size_t uart_hw_write(uint id, const(void)[] data)
    => _ports.write(id, data);

Page* uart_hw_rx_take(uint id)
    => _ports.rx_take(id);

UartRxTiming uart_hw_rx_timing(uint id)
    => _ports.timing(id);

size_t uart_hw_tx_pending(uint id)
{
    static if (has_dma)
    {
        auto guard = irq_critical();
        immutable size_t sent = _tx_length[id] ? _tx_length[id] - dma_remaining(tx_dma[id]) : 0;
        return _ports.tx_pending(id) - sent;
    }
    else
        return _ports.tx_pending(id);
}

UartCounters uart_hw_counters(uint id)
    => _ports.counters(id);

UartError uart_hw_check_errors(uint id)
    => _ports.take_errors(id);

bool uart_hw_tx_done(uint id)
    => !(reg_read(uart_base[id] + cr1) & cr1_ue) || _ports.tx_done(id);

// Blocking console output for early boot and fault context; queued output goes first. Each
// byte is its own critical section, so the ISR never shares the ring or TDR mid-step.
void uart0_hw_puts(const(char)[] s)
{
    import urt.driver.uart : console_uart;

    enum base = uart_base[console_uart];
    if (!(reg_read(base + cr1) & cr1_ue))
        return;
    size_t i = 0;
    uint spins = 0;
    while (i < s.length && spins < puts_stall_spins)
    {
        auto guard = irq_critical();
        if (reg_read(base + sr) & st_txe)
        {
            if (_ports.tx_queued(console_uart))
                tx_fill(console_uart);
            else
                reg_write(base + tdr, s[i++]);
            static if (has_dma)
                spins = _tx_length[console_uart] ? spins + 1 : 0;
            else
                spins = 0;
        }
        else
            ++spins;
    }
}


private:

// the RX, error and gap interrupts the port runs on
void arm(uint id)
{
    immutable base = uart_base[id];
    immutable uint c1 = reg_read(base + cr1);
    static if (has_fifo)
        enum uint rx_ie3 = cr3_rxftie, rx_ie1 = 0;
    else static if (has_dma)
    {
        enum uint rx_ie3 = cr3_dmar | cr3_dmat, rx_ie1 = cr1_rxneie;
        RxRing* ring = &_rx_ring[id];
        ring.seen = 0;
        ring.quiet = false;
        ring.discard = false;
        ring.slice_end = 0;
        dma_start(rx_dma[id], cast(size_t)(uart_base[id] + rdr), ring.bytes, ring.size, dma_mem_step | dma_urgent | (ring.half_irq ? dma_irq_half : 0) | dma_irq_done);
    }
    else
        enum uint rx_ie3 = 0, rx_ie1 = cr1_rxneie;
    reg_write(base + cr3, reg_read(base + cr3) | cr3_eie | rx_ie3);
    reg_write(base + cr1, c1 | rx_ie1 | (c1 & cr1_pce ? cr1_peie : 0) | (has_dma ? 0 : gap_ie(id)));
}

version (STM32F4)   enum legacy_usart = true;
else version (CH32) enum legacy_usart = true;
else                enum legacy_usart = false;

// The CH32 routes a port by AFIO remap, not per pin: its inputs are plain pulled-up inputs, and the route's af is the remap.
version (CH32)
{
    enum uint first_remap2_port = 3;    // UART4 onwards remap in PCFR2, two bits each from bit 16

    void output_function(uint pin, uint)
    {
        gpio_set_function(pin, 0);
    }

    void input_function(uint pin, uint)
    {
        gpio_input_init(pin, Pull.up);
    }

    // 16-bit registers on a 32-bit stride.
    uint reg_read(ulong addr)
    {
        import core.volatile : volatileLoad;
        return volatileLoad(cast(ushort*)cast(size_t)addr);
    }

    void reg_write(ulong addr, uint value)
    {
        import core.volatile : volatileStore;
        volatileStore(cast(ushort*)cast(size_t)addr, cast(ushort)value);
    }
}
else
{
    void output_function(uint pin, uint af)
    {
        gpio_set_function(pin, af);
    }

    void input_function(uint pin, uint af)
    {
        gpio_set_function(pin, af, Pull.up);
    }
}

// F4 has no receiver timeout and takes the one-character IDLE line as its gap; F7 and H7 time 3.5
// characters, save LPUART1, which has no timeout either.
static if (legacy_usart)
{
    enum uint sr = 0x00, rdr = 0x04, tdr = 0x04, brr = 0x08, cr1 = 0x0C, cr2 = 0x10, cr3 = 0x14;
    enum uint cr1_ue = 1 << 13;
}
else
{
    enum uint cr1 = 0x00, cr2 = 0x04, cr3 = 0x08, brr = 0x0C, rtor = 0x14, sr = 0x1C, icr = 0x20, rdr = 0x24, tdr = 0x28;
    enum uint cr1_ue = 1 << 0;
    enum uint cr1_rtoie = 1 << 26;
    enum uint cr2_rtoen = 1 << 23;
    enum uint cr3_dem = 1 << 14;
    enum uint cr3_dep = 1 << 15;
    enum uint st_rtof = 1 << 11;
}
enum uint cr1_idleie = 1 << 4;
enum uint st_idle = 1 << 4;

// The H7 U(S)ARTs and LPUART1 have 16-byte FIFOs: RX interrupts at a fill threshold, TX once half the
// FIFO is free.
// The CH32 has none, and moves both directions by DMA.
// TODO: F4 and F7 have none and take an interrupt per byte; RX wants circular DMA with IDLE/RTO (TODO.md).
version (CH32)
    enum bool has_dma = true;
else
    enum bool has_dma = false;

version (STM32H7)
{
    enum bool has_fifo = true;
    enum bool has_lpuart = true;
    enum uint lpuart = 8;
    enum uint lpuart_presc = 0x2C;
    import urt.driver.stm32 : pclk4_hz, rcc_apb4enr;
}
else
{
    enum bool has_fifo = false;
    enum bool has_lpuart = false;
}

static if (has_fifo)
{
    enum uint cr1_fifoen = 1 << 29;
    enum uint cr3_txftie = 1 << 23;
    enum uint cr3_rxftie = 1 << 28;
    enum uint tx_level_half = 2;

    static immutable ubyte[3] rx_level_bytes = [ 2, 4, 8 ];

    // the deepest RX threshold within the characters of the RX latency, and never past half the FIFO, which
    // leaves eight characters of ISR latency before an overrun
    uint rx_level(uint chars) pure
    {
        uint level = 0;
        while (level + 1 < rx_level_bytes.length && rx_level_bytes[level + 1] <= chars)
            ++level;
        return level;
    }
}

enum uint cr1_re     = 1 << 2;
enum uint cr1_te     = 1 << 3;
enum uint cr1_rxneie = 1 << 5;
enum uint cr1_tcie   = 1 << 6;
enum uint cr1_txeie  = 1 << 7;
enum uint cr1_peie   = 1 << 8;
enum uint cr1_ps     = 1 << 9;
enum uint cr1_pce    = 1 << 10;
enum uint cr1_m      = 1 << 12;
enum uint cr3_eie    = 1 << 0;
enum uint cr3_dmar   = 1 << 6;
enum uint cr3_dmat   = 1 << 7;
enum uint cr3_rtse   = 1 << 8;
enum uint cr3_ctse   = 1 << 9;

enum uint st_pe   = 1 << 0;
enum uint st_fe   = 1 << 1;
enum uint st_ne   = 1 << 2;
enum uint st_ore  = 1 << 3;
enum uint st_rxne = 1 << 5;
enum uint st_tc   = 1 << 6;
enum uint st_txe  = 1 << 7;
enum uint st_line = st_pe | st_fe | st_ne;

static immutable UartError[16] sr_errors = () {
    UartError[16] t;
    foreach (i; 0 .. 16)
        t[i] = cast(UartError)((i & st_pe ? UartError.parity : 0) | (i & st_fe ? UartError.framing : 0) | (i & st_ne ? UartError.noise : 0) | (i & st_ore ? UartError.overrun : 0));
    return t;
}();

enum uint pa = 0, pb = 16, pc = 32, pd = 48, pe = 64, pf = 80, pg = 96, ph = 112, pi = 128, pj = 144, pk = 160;

version (CH32)
{
    static immutable ulong[8] uart_base = [
        0x4001_3800, 0x4000_4400, 0x4000_4800, 0x4000_4C00,
        0x4000_5000, 0x4000_1800, 0x4000_1C00, 0x4000_2000,
    ];
    static immutable ubyte[8] clock_reg = [rcc_apb2enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr];
    static immutable ubyte[8] clock_bit = [14, 17, 18, 19, 20, 6, 7, 8];
    static immutable ubyte[8] uart_irq = [53, 54, 55, 68, 69, 87, 88, 89];
    static immutable ubyte[8] default_tx = [pa + 9, pa + 2, pb + 10, pc + 10, pc + 12, pc + 0, pc + 2, pc + 4];
    static immutable ubyte[8] default_rx = [pa + 10, pa + 3, pb + 11, pc + 11, pd + 2, pc + 1, pc + 3, pc + 5];
}
else static if (has_lpuart)
{
    static immutable ulong[9] uart_base = [
        0x4001_1000, 0x4000_4400, 0x4000_4800, 0x4000_4C00,
        0x4000_5000, 0x4001_1400, 0x4000_7800, 0x4000_7C00, 0x5800_0C00,
    ];
    static immutable ubyte[9] clock_reg = [rcc_apb2enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb2enr, rcc_apb1enr, rcc_apb1enr, rcc_apb4enr];
    static immutable ubyte[9] clock_bit = [4, 17, 18, 19, 20, 5, 30, 31, 3];
    static immutable ubyte[9] uart_irq = [37, 38, 39, 52, 53, 71, 82, 83, 142];
    static immutable ubyte[9] default_tx = [pa + 9, pa + 2, pb + 10, pa + 0, pc + 12, pc + 6, pf + 7, pe + 1, pa + 9];
    static immutable ubyte[9] default_rx = [pa + 10, pa + 3, pb + 11, pa + 1, pd + 2, pc + 7, pf + 6, pe + 0, pa + 10];
}
else
{
    static immutable ulong[8] uart_base = [
        0x4001_1000, 0x4000_4400, 0x4000_4800, 0x4000_4C00,
        0x4000_5000, 0x4001_1400, 0x4000_7800, 0x4000_7C00,
    ];
    static immutable ubyte[8] clock_reg = [rcc_apb2enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb1enr, rcc_apb2enr, rcc_apb1enr, rcc_apb1enr];
    static immutable ubyte[8] clock_bit = [4, 17, 18, 19, 20, 5, 30, 31];
    static immutable ubyte[8] uart_irq = [37, 38, 39, 52, 53, 71, 82, 83];
    static immutable ubyte[8] default_tx = [pa + 9, pa + 2, pb + 10, pa + 0, pc + 12, pc + 6, pf + 7, pe + 1];
    static immutable ubyte[8] default_rx = [pa + 10, pa + 3, pb + 11, pa + 1, pd + 2, pc + 7, pf + 6, pe + 0];
}

__gshared UartPorts!(num_uarts, 0, tx_idle, tx_fill) _ports;
static if (has_dma)
{
    import urt.mem.pagepool : page_alloc, page_alloc_isr, page_free, page_free_isr, page_payload_size;

    static immutable ubyte[num_uarts] rx_dma = [dma1 + 4, dma1 + 5, dma1 + 2, dma2 + 2, dma2 + 1, dma2 + 6, dma2 + 8, dma2 + 10];
    static immutable ubyte[num_uarts] tx_dma = [dma1 + 3, dma1 + 6, dma1 + 1, dma2 + 4, dma2 + 3, dma2 + 5, dma2 + 7, dma2 + 9];

    // The port a channel serves, doubled, plus one for TX.
    static immutable ubyte[num_dma_channels] dma_use = () {
        ubyte[num_dma_channels] use;
        foreach (id; 0 .. num_uarts)
        {
            use[rx_dma[id]] = cast(ubyte)(id * 2);
            use[tx_dma[id]] = cast(ubyte)(id * 2 + 1);
        }
        return use;
    }();

    // DMA fills one page at a time. Short batches interrupt at half a page to leave room for ISR latency.
    // Longer batches use the full page. IDLE detects one quiet character and TIM7 times the remaining gap.
    struct RxRing
    {
        Page* page;
        ushort size;        // of the transfer
        ushort seen;        // bytes of it accounted for
        bool half_irq;
        bool discard;       // the DMA cannot identify which byte had a line error
        bool quiet;         // nothing has arrived since the line went idle
        uint character;     // timer ticks
        uint gap_rest;      // timer ticks from the idle character to the end of the frame
        uint slice;         // timer ticks a byte may wait while more arrive
        ulong gap_end;
        ulong slice_end;    // zero while none is timed

    nothrow @nogc:
        inout(ubyte)* bytes() inout
            => cast(inout(ubyte)*)page + page.offset;
    }

    __gshared RxRing[num_uarts] _rx_ring;
    __gshared bool _gap_timer_ready;
    __gshared bool _rx_untimed;                 // a port wants the timer sooner than it is set for
    __gshared ushort[num_uarts] _tx_length;     // of the transfer under way, zero when none is
}
else static if (!has_fifo)
    __gshared ushort[num_uarts] _rx_chars, _rx_count;

version (CH32)
{
    uint fck(uint id) pure
        => id == 0 ? pclk2_hz : pclk1_hz;
}
else
{
    uint fck(uint id) pure
        => id == 0 || id == 5 ? pclk2_hz : pclk1_hz;
}


bool has_receiver_timeout(uint id) pure
{
    static if (has_lpuart)
        return id != lpuart;
    else
        return !legacy_usart;
}

uint gap_ie(uint id) pure
{
    static if (legacy_usart)
        return cr1_idleie;
    else
        return has_receiver_timeout(id) ? cr1_rtoie : cr1_idleie;
}

uint gap_flag(uint id) pure
{
    static if (legacy_usart)
        return st_idle;
    else
        return has_receiver_timeout(id) ? st_rtof : st_idle;
}

// The RX trigger: the FIFO level, or without a FIFO the character count the ISR delivers at.
UartRxTiming rx_timing(uint id, ref const UartConfig cfg)
{
    immutable uint chars = uart_rx_chars(cfg);
    immutable ubyte gap = has_receiver_timeout(id) ? cfg.rx_gap : 10;
    static if (has_fifo)
        return UartRxTiming(uart_chars_us(cfg, rx_level_bytes[rx_level(chars)]), gap);
    else static if (has_dma)
    {
        RxRing* ring = &_rx_ring[id];
        immutable ubyte actual_gap = cfg.rx_gap < 10 ? 10 : cfg.rx_gap;
        ring.character = cast(uint)(ulong(uart_frame_bits(cfg)) * mtime_freq_hz / cfg.baud_rate);
        ring.gap_rest = cast(uint)(ulong(actual_gap - 10) * uart_frame_bits(cfg) * mtime_freq_hz / (10 * ulong(cfg.baud_rate)));
        ring.size = cast(ushort)(page_payload_size(0) - rx_tag_size - ring.page.headroom);
        ring.half_irq = chars < ring.size;
        immutable uint trigger = ring.half_irq ? (ring.size + 1) / 2 : ring.size;
        immutable uint batch = chars < trigger ? chars : trigger;
        ring.slice = batch * ring.character;
        return UartRxTiming(uart_chars_us(cfg, batch), actual_gap);
    }
    else
    {
        _rx_chars[id] = cast(ushort)(chars < ushort.max ? chars : ushort.max);
        return UartRxTiming(uart_chars_us(cfg, _rx_chars[id]), gap);
    }
}

// DE assertion and deassertion in sample times, sixteenths of a bit, which DEAT and DEDT hold up to 31.
// DEAT and DEDT count sixteenths of a bit on a USART, and BRR[20:11] cycles of the prescaled clock on LPUART
uint de_time(uint us, ulong unit_hz) pure
{
    immutable ulong t = us * unit_hz / 1_000_000;
    return t < 31 ? cast(uint)t : 31;
}

// Oversampling by 16 takes a BRR from 16 to 0xFFFF.
bool usart_divider(uint clock, uint baud, out uint div) pure
{
    immutable ulong d = (ulong(clock) + baud / 2) / baud;
    if (d < 16 || d > 0xFFFF || !uart_rate_close(baud, clock, d))
        return false;
    div = cast(uint)d;
    return true;
}

static if (has_lpuart)
{
    static immutable ushort[12] lpuart_prescalers = [ 1, 2, 4, 6, 8, 10, 12, 16, 32, 64, 128, 256 ];

    // BRR is 256 * fck / baud in 0x300 to 0xFFFFF; a slow baud takes the smallest prescaler that fits
    bool lpuart_divider(uint clock, uint baud, out uint presc, out uint div) pure
    {
        foreach (i, p; lpuart_prescalers)
        {
            immutable ulong d = (ulong(clock / p) * 256 + baud / 2) / baud;
            if (d > 0xF_FFFF)
                continue;
            if (d < 0x300)
                return false;
            presc = cast(uint)i;
            div = cast(uint)d;
            return true;
        }
        return false;
    }
}

enum Signal : ubyte
{
    tx,
    rx,
    rts,        // DE too: RS-485 drives it on the RTS pin
    cts,
}

struct UartRoute
{
    ubyte pin, port;
    Signal signal;
    ubyte af;
}

// The alternate function that carries a port's signal on a pin, or ubyte.max where that pin cannot.
ubyte route_af(uint id, Signal signal, uint pin) pure
{
    foreach (ref r; uart_routes)
    {
        if (r.port == id && r.signal == signal && r.pin == pin)
            return r.af;
    }
    return ubyte.max;
}

static assert(() {
    foreach (id; 0 .. num_uarts)
    {
        if (route_af(id, Signal.tx, default_tx[id]) == ubyte.max || route_af(id, Signal.rx, default_rx[id]) == ubyte.max)
            return false;
    }
    return true;
}(), "every port's default pins carry its TX and RX");

// The CH32's af is the port's AFIO remap; only the default pins and the remaps WCH's own code exercises
// (the 8-UART server's USART6 on PE10/PE11) are listed until the reference manual's tables are to hand.
version (CH32)
{
    static immutable UartRoute[18] uart_routes = [
        UartRoute(pa + 9, 0, Signal.tx, 0), UartRoute(pa + 10, 0, Signal.rx, 0),
        UartRoute(pa + 2, 1, Signal.tx, 0), UartRoute(pa + 3, 1, Signal.rx, 0),
        UartRoute(pb + 10, 2, Signal.tx, 0), UartRoute(pb + 11, 2, Signal.rx, 0),
        UartRoute(pc + 10, 3, Signal.tx, 0), UartRoute(pc + 11, 3, Signal.rx, 0),
        UartRoute(pc + 12, 4, Signal.tx, 0), UartRoute(pd + 2, 4, Signal.rx, 0),
        UartRoute(pc + 0, 5, Signal.tx, 0), UartRoute(pc + 1, 5, Signal.rx, 0),
        UartRoute(pe + 10, 5, Signal.tx, 2), UartRoute(pe + 11, 5, Signal.rx, 2),
        UartRoute(pc + 2, 6, Signal.tx, 0), UartRoute(pc + 3, 6, Signal.rx, 0),
        UartRoute(pc + 4, 7, Signal.tx, 0), UartRoute(pc + 5, 7, Signal.rx, 0),
    ];
}
// Generated by tools/stm32_uart_routes.py from ST's STM32_open_pin_data, the CubeMX pin database.
else version (STM32H7)
{
    static immutable UartRoute[83] uart_routes = [
        UartRoute(pa + 9, 0, Signal.tx, 7), UartRoute(pb + 6, 0, Signal.tx, 7), UartRoute(pb + 14, 0, Signal.tx, 4),
        UartRoute(pa + 10, 0, Signal.rx, 7), UartRoute(pb + 7, 0, Signal.rx, 7),
        UartRoute(pb + 15, 0, Signal.rx, 4),
        UartRoute(pa + 12, 0, Signal.rts, 7),
        UartRoute(pa + 11, 0, Signal.cts, 7),
        UartRoute(pa + 2, 1, Signal.tx, 7), UartRoute(pd + 5, 1, Signal.tx, 7),
        UartRoute(pa + 3, 1, Signal.rx, 7), UartRoute(pd + 6, 1, Signal.rx, 7),
        UartRoute(pa + 1, 1, Signal.rts, 7), UartRoute(pd + 4, 1, Signal.rts, 7),
        UartRoute(pa, 1, Signal.cts, 7), UartRoute(pd + 3, 1, Signal.cts, 7),
        UartRoute(pb + 10, 2, Signal.tx, 7), UartRoute(pc + 10, 2, Signal.tx, 7),
        UartRoute(pd + 8, 2, Signal.tx, 7),
        UartRoute(pb + 11, 2, Signal.rx, 7), UartRoute(pc + 11, 2, Signal.rx, 7),
        UartRoute(pd + 9, 2, Signal.rx, 7),
        UartRoute(pb + 14, 2, Signal.rts, 7), UartRoute(pd + 12, 2, Signal.rts, 7),
        UartRoute(pb + 13, 2, Signal.cts, 7), UartRoute(pd + 11, 2, Signal.cts, 7),
        UartRoute(pa, 3, Signal.tx, 8), UartRoute(pa + 12, 3, Signal.tx, 6), UartRoute(pb + 9, 3, Signal.tx, 8),
        UartRoute(pc + 10, 3, Signal.tx, 8), UartRoute(pd + 1, 3, Signal.tx, 8),
        UartRoute(ph + 13, 3, Signal.tx, 8),
        UartRoute(pa + 1, 3, Signal.rx, 8), UartRoute(pa + 11, 3, Signal.rx, 6), UartRoute(pb + 8, 3, Signal.rx, 8),
        UartRoute(pc + 11, 3, Signal.rx, 8), UartRoute(pd, 3, Signal.rx, 8), UartRoute(ph + 14, 3, Signal.rx, 8),
        UartRoute(pi + 9, 3, Signal.rx, 8),
        UartRoute(pa + 15, 3, Signal.rts, 8), UartRoute(pb + 14, 3, Signal.rts, 8),
        UartRoute(pb, 3, Signal.cts, 8), UartRoute(pb + 15, 3, Signal.cts, 8),
        UartRoute(pb + 6, 4, Signal.tx, 14), UartRoute(pb + 13, 4, Signal.tx, 14),
        UartRoute(pc + 12, 4, Signal.tx, 8),
        UartRoute(pb + 5, 4, Signal.rx, 14), UartRoute(pb + 12, 4, Signal.rx, 14),
        UartRoute(pd + 2, 4, Signal.rx, 8),
        UartRoute(pc + 8, 4, Signal.rts, 8),
        UartRoute(pc + 9, 4, Signal.cts, 8),
        UartRoute(pc + 6, 5, Signal.tx, 7), UartRoute(pg + 14, 5, Signal.tx, 7),
        UartRoute(pc + 7, 5, Signal.rx, 7), UartRoute(pg + 9, 5, Signal.rx, 7),
        UartRoute(pg + 8, 5, Signal.rts, 7), UartRoute(pg + 12, 5, Signal.rts, 7),
        UartRoute(pg + 13, 5, Signal.cts, 7), UartRoute(pg + 15, 5, Signal.cts, 7),
        UartRoute(pa + 15, 6, Signal.tx, 11), UartRoute(pb + 4, 6, Signal.tx, 11),
        UartRoute(pe + 8, 6, Signal.tx, 7), UartRoute(pf + 7, 6, Signal.tx, 7),
        UartRoute(pa + 8, 6, Signal.rx, 11), UartRoute(pb + 3, 6, Signal.rx, 11),
        UartRoute(pe + 7, 6, Signal.rx, 7), UartRoute(pf + 6, 6, Signal.rx, 7),
        UartRoute(pe + 9, 6, Signal.rts, 7), UartRoute(pf + 8, 6, Signal.rts, 7),
        UartRoute(pe + 10, 6, Signal.cts, 7), UartRoute(pf + 9, 6, Signal.cts, 7),
        UartRoute(pe + 1, 7, Signal.tx, 8), UartRoute(pj + 8, 7, Signal.tx, 8),
        UartRoute(pe, 7, Signal.rx, 8), UartRoute(pj + 9, 7, Signal.rx, 8),
        UartRoute(pd + 15, 7, Signal.rts, 8),
        UartRoute(pd + 14, 7, Signal.cts, 8),
        UartRoute(pa + 9, 8, Signal.tx, 3), UartRoute(pb + 6, 8, Signal.tx, 8),
        UartRoute(pa + 10, 8, Signal.rx, 3), UartRoute(pb + 7, 8, Signal.rx, 8),
        UartRoute(pa + 12, 8, Signal.rts, 3),
        UartRoute(pa + 11, 8, Signal.cts, 3),
    ];
}
else version (STM32F7)
{
    static immutable UartRoute[54] uart_routes = [
        UartRoute(pa + 9, 0, Signal.tx, 7), UartRoute(pb + 6, 0, Signal.tx, 7),
        UartRoute(pa + 10, 0, Signal.rx, 7), UartRoute(pb + 7, 0, Signal.rx, 7),
        UartRoute(pa + 12, 0, Signal.rts, 7),
        UartRoute(pa + 11, 0, Signal.cts, 7),
        UartRoute(pa + 2, 1, Signal.tx, 7), UartRoute(pd + 5, 1, Signal.tx, 7),
        UartRoute(pa + 3, 1, Signal.rx, 7), UartRoute(pd + 6, 1, Signal.rx, 7),
        UartRoute(pa + 1, 1, Signal.rts, 7), UartRoute(pd + 4, 1, Signal.rts, 7),
        UartRoute(pa, 1, Signal.cts, 7), UartRoute(pd + 3, 1, Signal.cts, 7),
        UartRoute(pb + 10, 2, Signal.tx, 7), UartRoute(pc + 10, 2, Signal.tx, 7),
        UartRoute(pd + 8, 2, Signal.tx, 7),
        UartRoute(pb + 11, 2, Signal.rx, 7), UartRoute(pc + 11, 2, Signal.rx, 7),
        UartRoute(pd + 9, 2, Signal.rx, 7),
        UartRoute(pb + 14, 2, Signal.rts, 7), UartRoute(pd + 12, 2, Signal.rts, 7),
        UartRoute(pb + 13, 2, Signal.cts, 7), UartRoute(pd + 11, 2, Signal.cts, 7),
        UartRoute(pa, 3, Signal.tx, 8), UartRoute(pc + 10, 3, Signal.tx, 8),
        UartRoute(pa + 1, 3, Signal.rx, 8), UartRoute(pc + 11, 3, Signal.rx, 8),
        UartRoute(pa + 15, 3, Signal.rts, 8),
        UartRoute(pb, 3, Signal.cts, 8),
        UartRoute(pc + 12, 4, Signal.tx, 8),
        UartRoute(pd + 2, 4, Signal.rx, 8),
        UartRoute(pc + 8, 4, Signal.rts, 7),
        UartRoute(pc + 9, 4, Signal.cts, 7),
        UartRoute(pc + 6, 5, Signal.tx, 8), UartRoute(pg + 14, 5, Signal.tx, 8),
        UartRoute(pc + 7, 5, Signal.rx, 8), UartRoute(pg + 9, 5, Signal.rx, 8),
        UartRoute(pg + 8, 5, Signal.rts, 8), UartRoute(pg + 12, 5, Signal.rts, 8),
        UartRoute(pg + 13, 5, Signal.cts, 8), UartRoute(pg + 15, 5, Signal.cts, 8),
        UartRoute(pe + 8, 6, Signal.tx, 8), UartRoute(pf + 7, 6, Signal.tx, 8),
        UartRoute(pe + 7, 6, Signal.rx, 8), UartRoute(pf + 6, 6, Signal.rx, 8),
        UartRoute(pe + 9, 6, Signal.rts, 8), UartRoute(pf + 8, 6, Signal.rts, 8),
        UartRoute(pe + 10, 6, Signal.cts, 8), UartRoute(pf + 9, 6, Signal.cts, 8),
        UartRoute(pe + 1, 7, Signal.tx, 8),
        UartRoute(pe, 7, Signal.rx, 8),
        UartRoute(pd + 15, 7, Signal.rts, 8),
        UartRoute(pd + 14, 7, Signal.cts, 8),
    ];
}
else
{
    static immutable UartRoute[38] uart_routes = [
        UartRoute(pa + 9, 0, Signal.tx, 7), UartRoute(pb + 6, 0, Signal.tx, 7),
        UartRoute(pa + 10, 0, Signal.rx, 7), UartRoute(pb + 7, 0, Signal.rx, 7),
        UartRoute(pa + 12, 0, Signal.rts, 7),
        UartRoute(pa + 11, 0, Signal.cts, 7),
        UartRoute(pa + 2, 1, Signal.tx, 7), UartRoute(pd + 5, 1, Signal.tx, 7),
        UartRoute(pa + 3, 1, Signal.rx, 7), UartRoute(pd + 6, 1, Signal.rx, 7),
        UartRoute(pa + 1, 1, Signal.rts, 7), UartRoute(pd + 4, 1, Signal.rts, 7),
        UartRoute(pa, 1, Signal.cts, 7), UartRoute(pd + 3, 1, Signal.cts, 7),
        UartRoute(pb + 10, 2, Signal.tx, 7), UartRoute(pc + 10, 2, Signal.tx, 7),
        UartRoute(pd + 8, 2, Signal.tx, 7),
        UartRoute(pb + 11, 2, Signal.rx, 7), UartRoute(pc + 11, 2, Signal.rx, 7),
        UartRoute(pd + 9, 2, Signal.rx, 7),
        UartRoute(pb + 14, 2, Signal.rts, 7), UartRoute(pd + 12, 2, Signal.rts, 7),
        UartRoute(pb + 13, 2, Signal.cts, 7), UartRoute(pd + 11, 2, Signal.cts, 7),
        UartRoute(pa, 3, Signal.tx, 8), UartRoute(pc + 10, 3, Signal.tx, 8),
        UartRoute(pa + 1, 3, Signal.rx, 8), UartRoute(pc + 11, 3, Signal.rx, 8),
        UartRoute(pc + 12, 4, Signal.tx, 8),
        UartRoute(pd + 2, 4, Signal.rx, 8),
        UartRoute(pc + 6, 5, Signal.tx, 8), UartRoute(pg + 14, 5, Signal.tx, 8),
        UartRoute(pc + 7, 5, Signal.rx, 8), UartRoute(pg + 9, 5, Signal.rx, 8),
        UartRoute(pg + 8, 5, Signal.rts, 8), UartRoute(pg + 12, 5, Signal.rts, 8),
        UartRoute(pg + 13, 5, Signal.cts, 8), UartRoute(pg + 15, 5, Signal.cts, 8),
    ];
}

// TX refills on a free byte, or with a FIFO on half the FIFO free.
static if (has_fifo)
{
    enum uint tx_ie_reg = cr3, tx_ie = cr3_txftie;
}
else
{
    enum uint tx_ie_reg = cr1, tx_ie = cr1_txeie;
}

static if (has_dma)
{
    bool rx_ring_open(uint id, ushort headroom)
    {
        if (headroom + rx_tag_size >= page_payload_size(0))
            return false;
        _rx_ring[id].page = page_alloc(0, 1, headroom, page_payload_size(0) - headroom);
        return _rx_ring[id].page !is null;
    }

    // Notices what arrived since the last look.
    void rx_look(uint id, uint length)
    {
        RxRing* ring = &_rx_ring[id];
        if (length == ring.seen)
            return;
        ring.seen = cast(ushort)length;
        // IDLE stood until the first byte after it, and does not rise for that byte alone, so the timer looks for its end.
        ring.quiet = (reg_read(uart_base[id] + cr1) & cr1_rxneie) != 0;
        immutable ulong now = mtime_read();
        ring.gap_end = now + ring.character + ring.gap_rest;
        if (!ring.slice_end)
        {
            ring.slice_end = now + ring.slice;
            _rx_untimed = true;
        }
        _rx_untimed |= ring.quiet;
        rx_watch(id, cr1_idleie);
    }

    void rx_look(uint id)
    {
        rx_look(id, _rx_ring[id].size - dma_remaining(rx_dma[id]));
    }

    // Points the DMA at the ring's page and returns what was left of the last transfer. The USART keeps the byte that arrives
    // meanwhile and asks for it after, so this must be done within a character. The USART stops asking first: a request the
    // channel had taken when it stopped is served again when it goes on.
    uint rx_retarget(uint id)
    {
        DmaChannel* dma = dma_registers(rx_dma[id]);
        uint* control = cast(uint*)(uart_base[id] + cr3);
        immutable uint memory = cast(uint)cast(size_t)_rx_ring[id].bytes, length = _rx_ring[id].size;
        immutable uint on = volatileLoad(control), off = on & ~cr3_dmar;
        immutable uint mode = volatileLoad(&dma.cfgr), stopped = mode & ~dma_enable;
        volatileStore(control, off);
        volatileLoad(control);
        volatileLoad(&dma.cntr);                // a request already taken is served by then
        volatileStore(&dma.cfgr, stopped);
        immutable uint left = volatileLoad(&dma.cntr) & 0xFFFF;
        volatileStore(&dma.cntr, length);
        volatileStore(&dma.maddr, memory);
        volatileStore(&dma.cfgr, mode);
        volatileStore(control, on);
        dma_take_flags(rx_dma[id]);
        return left;
    }

    // Hands the page on and gives the DMA the next. With none to give, the DMA keeps the page while it has room.
    bool rx_deliver(uint id)
    {
        RxRing* ring = &_rx_ring[id];
        rx_look(id);
        if (!ring.seen)
            return false;
        if (ring.discard)
        {
            rx_retarget(id);
            ring.seen = 0;
            ring.slice_end = 0;
            return true;
        }
        Page* next = page_alloc_isr(0, 1, ring.page.headroom, page_payload_size(0) - ring.page.headroom);
        if (!next)
        {
            if (ring.seen < ring.size)
                return false;
            _ports.error(id, UartError.overrun);
            ring.discard = true;
            rx_retarget(id);
            ring.seen = 0;
            return true;
        }
        Page* page = ring.page;
        ring.page = next;
        immutable uint length = ring.size - rx_retarget(id);
        rx_look(id, length);
        ring.seen = 0;
        ring.slice_end = mtime_read() + ring.slice;
        _rx_untimed = true;
        // A DMA or timer interrupt may beat the USART interrupt to the error flags.
        if (reg_read(uart_base[id] + sr) & (st_line | st_ore))
        {
            ring.discard = true;
            page_free_isr(page);
            return true;
        }
        page.length = cast(ushort)length;
        _ports.receive_page(id, page);
        return true;
    }

    // Waits for the line to go idle, or for the first byte after it did.
    void rx_watch(uint id, uint enable)
    {
        immutable reg = uart_base[id] + cr1;
        immutable uint c1 = reg_read(reg);
        if (!(c1 & enable))
            reg_write(reg, (c1 & ~(cr1_idleie | cr1_rxneie)) | enable);
    }

    // The USART saw one idle character, which delivers what arrived. Bytes that follow before the rest of the gap passes
    // belong to the same frame.
    void rx_idle(uint id, uint wait)
    {
        RxRing* ring = &_rx_ring[id];
        ring.quiet = true;
        ring.gap_end = mtime_read() + wait + ring.gap_rest;
        _rx_untimed = true;
    }

    // Hands on what has waited long enough, ends the frames whose gap has passed, and times the next.
    void gap_service()
    {
        _rx_untimed = false;
        ulong next = ulong.max;
        foreach (uint id; 0 .. num_uarts)
        {
            RxRing* ring = &_rx_ring[id];
            if (!ring.quiet && !ring.slice_end)
                continue;
            immutable ulong now = mtime_read();
            bool notify;
            // A lone-byte timeout is provisional. If DMA advanced, the line was busy.
            if (ring.quiet && now >= ring.gap_end)
                rx_look(id);
            if ((ring.quiet && now >= ring.gap_end) || (ring.slice_end && now >= ring.slice_end))
            {
                notify = rx_deliver(id);
                if (!notify)
                    ring.slice_end = ring.seen ? now + mtime_freq_hz / 1000 : 0;    // no page to be had: try again
                if (ring.quiet && now >= ring.gap_end)
                {
                    if (ring.seen)
                        ring.gap_end = ring.slice_end;
                    else
                    {
                        ring.quiet = false;
                        ring.slice_end = 0;
                        ring.discard = false;
                        notify |= _ports.gap(id);
                    }
                }
                if (notify)
                    _ports.notify(id);
            }
            if (ring.quiet && ring.gap_end < next)
                next = ring.gap_end;
            if (ring.slice_end && ring.slice_end < next)
                next = ring.slice_end;
        }
        _rx_untimed = false;
        if (next != ulong.max)
            oneshot_start(next);
    }

    void gap_isr(uint)
    {
        oneshot_ack();
        gap_service();
    }

    // Stops the transfer under way, leaving what it had not sent at the head of the queue.
    void tx_abort(uint id)
    {
        immutable uint length = _tx_length[id];
        if (!length)
            return;
        immutable uint channel = tx_dma[id];
        immutable uint sent = length - dma_remaining(channel);
        dma_stop(channel);
        _tx_length[id] = 0;
        if (sent)
            _ports.tx_advance(id, sent);
    }

    void dma_isr(uint irq)
    {
        immutable uint use = dma_use[dma_channel(irq)];
        immutable uint id = use >> 1;
        if (use & 1)
        {
            dma_take_flags(tx_dma[id]);
            tx_fill(id);
        }
        else
        {
            // A page handed on since the interrupt was raised took its flags.
            if (!dma_take_flags(rx_dma[id]))
                return;
            immutable bool delivered = rx_deliver(id);
            if (_rx_untimed)
                gap_service();
            if (delivered)
                _ports.notify(id);
        }
    }
}

// Caller holds interrupts off, or runs in the ISR. With DMA it retires the transfer under way once it is done and starts the
// next; the transmitter still holds two characters then, which covers the change-over.
void tx_fill(uint id)
{
    static if (has_dma)
    {
        immutable base = uart_base[id];
        immutable uint channel = tx_dma[id];
        if (_tx_length[id])
        {
            if (dma_remaining(channel))
                return;
            tx_abort(id);
            if (_tx_length[id])
                return;                 // the TX callback sent more, which started
        }
        const(ubyte)[] bytes = _ports.tx_bytes(id);
        immutable uint c1 = reg_read(base + cr1);
        if (!bytes.length)
        {
            if (_de[id].driving)
                reg_write(base + cr1, c1 | cr1_tcie);
            return;
        }
        reg_write(base + cr1, c1 & ~cr1_tcie);
        drive_enable(id, true);
        immutable bool empty = (reg_read(base + sr) & st_txe) != 0;
        _tx_length[id] = cast(ushort)(bytes.length < ushort.max ? bytes.length : ushort.max);
        dma_start(channel, cast(size_t)(base + tdr), bytes.ptr, _tx_length[id], dma_mem_step | dma_to_periph | dma_irq_done);
        // TC may stand from the last transfer, and is cleared once a character is in: before, it would only rise again.
        if (empty)
        {
            for (uint spins; dma_remaining(channel) == _tx_length[id] && spins < 100; ++spins)
            {}
            reg_write(base + sr, ~st_tc);
        }
    }
    else
    {
        immutable base = uart_base[id];
        while (reg_read(base + sr) & st_txe)
        {
            const(ubyte)[] bytes = _ports.tx_bytes(id);
            if (!bytes.length)
                break;
            size_t n;
            while (n < bytes.length && (reg_read(base + sr) & st_txe))
                reg_write(base + tdr, bytes[n++]);
            _ports.tx_advance(id, n);
        }
        uint ie = reg_read(base + tx_ie_reg);
        ie = _ports.tx_queued(id) ? ie | tx_ie : ie & ~tx_ie;
        reg_write(base + tx_ie_reg, ie);
    }
}

// These parts have no driver-enable output: the line is driven from the first byte until TC reports the last one gone.
version (CH32)
{
    struct SoftDe
    {
        bool enabled, active_high, driving;
        ubyte gpio;
    }

    __gshared SoftDe[num_uarts] _de;

    void drive_enable(uint id, bool drive)
    {
        SoftDe* de = &_de[id];
        if (!de.enabled || de.driving == drive)
            return;
        de.driving = drive;
        gpio_output_set(de.gpio, drive == de.active_high);
    }
}

bool tx_idle(uint id)
    => (reg_read(uart_base[id] + sr) & st_tc) != 0;

void uart_isr(uint irq)
{
    uint id = 0;
    while (uart_irq[id] != irq)
        ++id;
    immutable base = uart_base[id];

    immutable uint status = reg_read(base + sr);
    immutable uint gap = gap_flag(id);
    uint read;
    uint fault;
    static if (has_dma)
    {
        // SR then DR clears the flags, but reading DR here can take a byte from the DMA, so only an error does it, whose
        // frame is lost already. IDLE clears when the DMA reads the next byte; until then its interrupt is off, and the
        // next byte's own, which turns it back on, takes its place.
        fault = status & (st_line | st_ore);
        if (fault)
            _rx_ring[id].discard = true;
        if (fault && !(status & st_rxne))
            reg_read(base + rdr);
        immutable bool first = (reg_read(base + cr1) & cr1_rxneie) != 0;
        if (first)
        {
            for (uint spins; (reg_read(base + sr) & st_rxne) && spins < 100; ++spins)
            {}
        }
        rx_look(id);
    }
    else static if (legacy_usart)
    {
        // SR then DR clears RXNE, the line errors, ORE and IDLE; SR is read again just before DR, so a
        // byte that completed since the first read is the one DR returns and is kept.
        if (status & (st_rxne | st_line | st_ore | gap))
        {
            immutable uint now = reg_read(base + sr);
            immutable ubyte b = cast(ubyte)reg_read(base + rdr);
            fault = now & (st_line | st_ore);
            if ((now & st_rxne) && !(now & st_line))
            {
                _ports.receive(id, b);
                ++read;
            }
        }
    }
    else
    {
        // In FIFO mode PE, FE and NE describe the byte at the head of RDR, so each is read before its byte.
        while (true)
        {
            immutable uint now = reg_read(base + sr);
            if (now & st_line)
            {
                fault |= now & st_line;
                reg_write(base + icr, now & st_line);
            }
            if (!(now & st_rxne))
                break;
            immutable ubyte b = cast(ubyte)reg_read(base + rdr);
            if (!(now & st_line))
            {
                _ports.receive(id, b);
                ++read;
            }
        }
        if (status & (st_ore | gap))
            reg_write(base + icr, status & (st_ore | gap));
        fault |= status & st_ore;
    }
    if (fault)
        _ports.error(id, sr_errors[fault]);
    static if (has_dma)
    {
        enum bool ended = false;
        bool delivered;
        if (!first)
        {
            if (status & gap)
            {
                rx_watch(id, cr1_rxneie);
                rx_idle(id, 0);
                delivered = rx_deliver(id);     // which looks again, for a byte that beat its interrupt being turned on
            }
        }
        else if (reg_read(base + cr1) & cr1_rxneie)
            rx_idle(id, _rx_ring[id].character);    // the DMA has yet to count the byte
        if (fault)
            delivered |= rx_deliver(id);
        if (_rx_untimed)
            gap_service();
    }
    else
        immutable bool ended = (status & gap) && _ports.gap(id);

    bool deliver;
    static if (has_dma)
        deliver = delivered;
    else static if (has_fifo)
        deliver = read != 0 || ended;
    else
    {
        _rx_count[id] += read;
        deliver = _rx_count[id] >= _rx_chars[id] || ended;
    }
    if (deliver || fault)
    {
        static if (!has_fifo && !has_dma)
            _rx_count[id] = 0;
        _ports.notify(id);
    }
    static if (!has_dma)
    {
        if (reg_read(base + tx_ie_reg) & tx_ie)
            tx_fill(id);
    }
    version (CH32)
    {
        immutable uint c1 = reg_read(base + cr1);
        if ((c1 & cr1_tcie) && !_ports.tx_queued(id) && (reg_read(base + sr) & st_tc))
        {
            drive_enable(id, false);
            reg_write(base + cr1, c1 & ~cr1_tcie);
        }
    }
}


unittest
{
    assert(de_time(0, 16 * 115_200) == 0 && de_time(1000, 16 * 115_200) == 31, "DE times clamp at 31 units");
    assert(de_time(10, 16 * 115_200) == 18, "10 us at 115200 is 18 sixteenths of a bit");
    uint div;
    assert(usart_divider(100_000_000, 115_200, div) && div == 868, "115200 from 100 MHz");
    assert(!usart_divider(100_000_000, 1200, div) && !usart_divider(100_000_000, 7_000_000, div), "past BRR's range either way");
    static if (has_fifo)
    {
        assert(rx_level(4) == 1 && rx_level(35) == 2 && rx_level(0) == 0, "the RX threshold caps at half the FIFO");
    }
    static if (has_lpuart)
    {
        uint presc;
        assert(lpuart_divider(100_000_000, 115_200, presc, div) && presc == 0 && div == 222_222, "LPUART at 115200 needs no prescaler");
        assert(lpuart_divider(100_000_000, 9600, presc, div) && presc == 2, "9600 needs a prescaler of 4");
        lpuart_divider(100_000_000, 115_200, presc, div);
        assert(de_time(10, 100_000_000 / (div >> 11)) == 9, "an LPUART DE unit at 115200 is 108 cycles, so 10 us is 9 of them");
    }
}
