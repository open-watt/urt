module urt.driver.ameba.uart;

import core.volatile;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.uart : DriveMode, FlowControl, Parity, StopBits, UartConfig, UartCounters, UartError, UartRxCallback,
    UartRxTiming, UartTxCallback, uart_chars_us;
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
    write_reg(fcr, read_reg(fcr) & ~(3u << 6));
    _ports.start(id, rx_cb, tx_cb, UartRxTiming(uart_chars_us(cfg, 1), 0));
    irq_handler_set(log_irq, &uart_isr);
    write_reg(ier, rx_irq | line_irq);
    irq_line_enable(log_irq);
    return true;
}

void uart_hw_close(uint id)
{
    irq_line_disable(log_irq);
    write_reg(ier, 0);
    irq_handler_set(log_irq, null);
    _ports.release(id);
}

bool uart_hw_reconfigure(uint id, ref const UartConfig cfg)
    => supported(id, cfg);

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
        if (!(read_reg(lsr) & tx_ready))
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
enum uint ier = 0x04, lsr = 0x14, data_reg = 0x24, fcr = 0x54;
enum uint rx_irq = 1, tx_irq = 2, line_irq = 4;
enum uint rx_ready = 1, tx_ready = 1 << 5, tx_empty = 1 << 6;

__gshared UartPorts!(num_uarts, 0, tx_idle, tx_fill) _ports;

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

bool tx_idle(uint id)
    => (read_reg(lsr) & tx_empty) != 0;

void tx_fill(uint id)
{
    if (read_reg(lsr) & tx_ready)
    {
        auto bytes = _ports.tx_bytes(id);
        if (bytes.length)
        {
            write_reg(data_reg, bytes[0]);
            _ports.tx_advance(id, 1);
        }
    }
    write_reg(ier, rx_irq | line_irq | (_ports.tx_queued(id) ? tx_irq : 0));
}

void uart_isr(uint irq)
{
    bool notify;
    for (;;)
    {
        immutable status = read_reg(lsr);
        if (status & 0x1E)
        {
            if (status & 2)
                _ports.error(0, UartError.overrun);
            if (status & 4)
                _ports.error(0, UartError.parity);
            if (status & 8)
                _ports.error(0, UartError.framing);
            if (status & 16)
                _ports.error(0, UartError.break_);
            notify = true;
        }
        if (!(status & rx_ready))
            break;
        immutable data = read_reg(data_reg);
        if (!(status & 0x1C))
            _ports.receive(0, cast(ubyte)data);
        notify = true;
    }
    if (notify)
        _ports.notify(0);
    if (read_reg(ier) & tx_irq)
        tx_fill(0);
}
