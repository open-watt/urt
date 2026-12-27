module urt.driver.ameba.uart;

import core.volatile;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.uart : DriveMode, FlowControl, Parity, StopBits, UartConfig, UartCounters, UartError, UartRxCallback,
    UartRxTiming, UartTxCallback, uart_chars_us, uart_gap_tenths, uart_rx_chars, uart_rx_gap_bits;
import urt.driver.uart_core : UartPorts, puts_stall_spins;
import urt.mem.page : Page;

nothrow @nogc:

enum num_uarts = 1;
enum uint uart_drive_modes = 1 << DriveMode.interrupt;
enum uint uart_data_bits = 1 << 8;
enum uint uart_parities = 1 << Parity.none;
enum uint uart_stop_bits = 1 << StopBits.one;
enum uint uart_flow_controls = 1 << FlowControl.none;
enum bool uart_has_rs485 = false;
enum bool uart_has_pin_select = false;

// UART0 is the bootloader's LOGUART (UART2). Keep its clock, pin routing and baud divisor intact.
bool uart_hw_open(uint id, ref const UartConfig cfg, UartRxCallback rx_cb, UartTxCallback tx_cb)
{
    if (!supported(id, cfg) || !_ports.acquire(id, cfg))
        return false;
    irq_line_disable(log_irq);
    write_reg(ier, 0);
    _ports.start(id, rx_cb, tx_cb, configure_rx(cfg));
    irq_handler_set(log_irq, &uart_isr);
    write_reg(ier, receive_irqs);
    irq_line_enable(log_irq);
    return true;
}

void uart_hw_close(uint id)
{
    irq_line_disable(log_irq);
    write_reg(ier, 0);
    write_reg(fcr, read_reg(fcr) | clear_rx);
    irq_handler_set(log_irq, null);
    _ports.release(id);
}

bool uart_hw_reconfigure(uint id, ref const UartConfig cfg)
{
    if (!supported(id, cfg))
        return false;
    auto guard = irq_critical();
    _ports.reconfigure(id, cfg, configure_rx(cfg));
    return true;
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
    => _ports.tx_pending(id);

UartCounters uart_hw_counters(uint id)
    => _ports.counters(id);

UartError uart_hw_check_errors(uint id)
    => _ports.take_errors(id);

bool uart_hw_tx_done(uint id)
    => _ports.tx_done(id);

void uart0_hw_puts(const(char)[] s)
{
    size_t i;
    uint spins;
    while (i < s.length && spins < puts_stall_spins)
    {
        auto guard = irq_critical();
        if (!(line_status() & tx_ready))
        {
            ++spins;
            continue;
        }
        if (_ports.tx_queued(0))
            tx_fill(0);
        else
            write_reg(data_reg, s[i++]);
        spins = 0;
    }
}

private:

enum uint base = 0x48012000;
enum uint log_irq = 3;
enum uint ier = 0x04, iir = 0x08, lsr = 0x14, data_reg = 0x24, rx_path = 0x40, fcr = 0x54;
enum uint line_irq = 4, receive_irqs = 1 | line_irq | (1 << 5), tx_irq = 2;
enum uint fifo_cause = 2, line_cause = 3, timeout_cause = 6;
enum uint report_rx_errors = 1, clear_rx = 1 << 1;
enum uint rx_ready = 1, tx_ready = 1 << 5, tx_empty = 1 << 6;

__gshared UartPorts!(num_uarts, 0, tx_idle, tx_fill) _ports;
__gshared uint _trigger;

UartRxTiming configure_rx(ref const UartConfig cfg)
{
    // Leave a byte for the timeout after each threshold interrupt. The next level above one is four.
    _trigger = uart_rx_chars(cfg) >= 8 ? 8 : 4;
    // Allow a full character for the timeout. Shorter gaps can split back-to-back traffic.
    immutable uint requested = uart_rx_gap_bits(cfg);
    immutable uint bits = requested < 10 ? 10 : requested;
    write_reg(rx_path, (read_reg(rx_path) & 0xffff) | (bits << 16));
    write_reg(fcr, (read_reg(fcr) & ~(report_rx_errors | (3u << 6))) | ((_trigger == 8 ? 2u : 1u) << 6));
    return UartRxTiming(uart_chars_us(cfg, _trigger), uart_gap_tenths(cfg, bits));
}

bool supported(uint id, ref const UartConfig cfg) pure
{
    return id == 0 && cfg.baud_rate == 115200 && cfg.data_bits == 8 && cfg.stop_bits == StopBits.one &&
        cfg.parity == Parity.none && cfg.flow_control == FlowControl.none && !cfg.rs485.enabled &&
        (cfg.drive_mode == DriveMode.auto_ || cfg.drive_mode == DriveMode.interrupt) &&
        cfg.tx_gpio == ubyte.max && cfg.rx_gpio == ubyte.max;
}

uint read_reg(uint offset)
    => volatileLoad(cast(uint*)(base + offset));

void write_reg(uint offset, uint value)
{
    volatileStore(cast(uint*)(base + offset), value);
}

// Reading LSR clears overrun even when the transmitter only needs its ready bit.
uint line_status()
{
    immutable status = read_reg(lsr);
    if (status & 2)
        _ports.error(0, UartError.overrun);
    return status;
}

bool tx_idle(uint id)
    => (line_status() & tx_empty) != 0;

void tx_fill(uint id)
{
    if (line_status() & tx_ready)
    {
        auto bytes = _ports.tx_bytes(id);
        if (bytes.length)
        {
            write_reg(data_reg, bytes[0]);
            _ports.tx_advance(id, 1);
        }
    }
    write_reg(ier, (read_reg(ier) & ~tx_irq) | (_ports.tx_queued(id) ? tx_irq : 0));
}

void uart_isr(uint irq)
{
    immutable cause = (read_reg(iir) >> 1) & 7;
    uint remaining;
    if (cause == fifo_cause)
        remaining = _trigger - 1;
    else if (cause == timeout_cause)
        remaining = 16;
    bool notify;
    if (remaining || cause == line_cause)
    {
        uint status = line_status();
        notify = (status & 2) != 0;
        // LOGUART reports framing, parity and break on the byte just popped.
        // A line interrupt alone must leave the last byte for the idle timeout.
        while (remaining && (status & rx_ready))
        {
            --remaining;
            immutable data = read_reg(data_reg);
            status = line_status();
            if (status & 4)
                _ports.error(0, UartError.parity);
            if (status & 8)
                _ports.error(0, UartError.framing);
            if (status & 16)
                _ports.error(0, UartError.break_);
            if (!(status & 0x1C))
                _ports.receive(0, cast(ubyte)data);
            notify = true;
        }
    }
    if (cause == timeout_cause && _ports.gap(0))
        notify = true;
    if (notify)
        _ports.notify(0);
    if (read_reg(ier) & tx_irq)
        tx_fill(0);
}
