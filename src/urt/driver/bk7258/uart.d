// BK7258 and BK7239N UARTs, numbered from 0: UART0 is the console. 128-byte FIFOs clocked from the crystal. Registers
// follow the vendor SDK, middleware/soc/<chip>/soc/uart_struct.h.
module urt.driver.bk7258.uart;

import urt.driver.bk7258 : SysReg, reg_read, reg_write, sys_read, sys_write, xtal_hz;
import urt.driver.gpio : Pull, gpio_release, gpio_set_function, num_gpio;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.uart : DriveMode, FlowControl, Parity, StopBits, UartConfig, UartCounters, UartError, UartRxCallback,
    UartRxTiming, UartTxCallback, uart_chars_us, uart_gap_tenths, uart_rate_close, uart_rx_chars, uart_rx_gap_bits;
import urt.driver.uart_core : UartPorts, puts_stall_spins;
import urt.mem.page : Page;
import urt.time : MonoTime, getTime, usecs;

nothrow @nogc:

version (BK7239N)
{
    enum num_uarts = 4;
    enum bool uart_has_pin_select = true;
}
else
{
    enum num_uarts = 3;
    enum bool uart_has_pin_select = false;
}
enum uint uart_drive_modes = 1 << DriveMode.interrupt;
enum uint uart_data_bits = 0xF << 5;
enum uint uart_parities = 1 << Parity.none | 1 << Parity.even | 1 << Parity.odd;
enum uint uart_stop_bits = 1 << StopBits.one | 1 << StopBits.two;
enum uint uart_flow_controls = 1 << FlowControl.none;
enum bool uart_has_rs485 = false;

bool uart_hw_open(uint id, ref const UartConfig cfg, UartRxCallback rx_cb, UartTxCallback tx_cb)
{
    if (!divisor(cfg.baud_rate) || !pins_available(id, cfg) || !_ports.acquire(id, cfg))
        return false;
    claim_pins(id, cfg);
    clock_enable(id);
    configure(id, cfg);
    immutable port = &hardware[id];
    route_pins(id);
    _ports.start(id, rx_cb, tx_cb, line_timing(id, cfg));
    irq_handler_set(port.irq, &uart_isr);
    write(id, Reg.int_enable, rx_interrupts);
    irq_line_enable(port.irq);
    return true;
}

// The console keeps its pins and transmitter for uart0_hw_puts.
void uart_hw_close(uint id)
{
    immutable port = &hardware[id];
    irq_line_disable(port.irq);
    write(id, Reg.int_enable, 0);
    irq_handler_set(port.irq, null);
    if (id != 0)
    {
        write(id, Reg.config, 0);
        gpio_release(tx_pin(id));
        gpio_release(rx_pin(id));
        free_pins(id);
    }
    _ports.release(id);
}

bool uart_hw_reconfigure(uint id, ref const UartConfig cfg)
{
    if (!divisor(cfg.baud_rate))
        return false;
    {
        auto guard = irq_critical();
        immutable enabled = read(id, Reg.int_enable);
        configure(id, cfg);
        _ports.reconfigure(id, cfg, line_timing(id, cfg));
        write(id, Reg.int_enable, enabled);
    }
    _ports.kick(id);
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

// The bootloader leaves the transmitter off; early boot and fault output need it before a port opens.
package(urt.driver.bk7258) void console_init()
{
    immutable cfg = UartConfig();
    clock_enable(0);
    configure(0, cfg);
    route_pins(0);
}

void uart0_hw_puts(const(char)[] s)
{
    size_t i;
    uint spins;
    while (i < s.length && spins < puts_stall_spins)
    {
        auto guard = irq_critical();
        if (!(read(0, Reg.fifo_status) & fifo_writable))
        {
            ++spins;
            continue;
        }
        if (_ports.tx_queued(0))
            tx_fill(0);
        else
            write(0, Reg.fifo_port, s[i++]);
        spins = 0;
    }
}

private:

struct Hardware
{
    uint base;
    ubyte irq;
    ubyte clock_bit;
    ubyte source_shift;     // the clock source in source_register
    ubyte tx_pin, rx_pin, tx_function, rx_function;
}

version (BK7239N)
{
    enum uint source_register = SysReg.clock_div3, source_mask = 1;
    static immutable Hardware[num_uarts] hardware = [
        Hardware(0x4482_0000, 4, 2, 12, 11, 10, 83, 82),
        Hardware(0x4583_0000, 15, 10, 13, 0, 1, 85, 84),
        Hardware(0x4584_0000, 16, 11, 14, 19, 18, 87, 86),
        Hardware(0x4581_0000, 9, 6, 15, 12, 13, 91, 90),
    ];
}
else
{
    // Three bits: a divider follows the source.
    enum uint source_register = SysReg.clock_div1, source_mask = 7;
    static immutable Hardware[num_uarts] hardware = [
        Hardware(0x4482_0000, 4, 2, 8, 11, 10, 0, 0),
        Hardware(0x4583_0000, 15, 10, 11, 0, 1, 0, 0),
        Hardware(0x4584_0000, 16, 11, 14, 31, 30, 1, 1),
    ];
}

enum Reg : uint
{
    control = 0x08,
    config = 0x10,
    fifo_config = 0x14,
    fifo_status = 0x18,
    fifo_port = 0x1c,
    int_enable = 0x20,
    int_status = 0x24,
    flow_config = 0x28,
    wake_config = 0x2c,
}

enum uint fifo_depth = 128;
enum uint fifo_empty = 1 << 17, fifo_writable = 1 << 20, fifo_readable = 1 << 21;
enum uint int_tx_level = 1 << 0, int_rx_level = 1 << 1, int_overflow = 1 << 2, int_parity = 1 << 3, int_stop = 1 << 4,
    int_rx_idle = 1 << 6;
enum uint int_errors = int_overflow | int_parity | int_stop;
enum uint rx_interrupts = int_rx_level | int_rx_idle | int_errors;

__gshared UartPorts!(num_uarts, 0, tx_idle, tx_fill) _ports;
__gshared uint[num_uarts] _char_ticks;
__gshared MonoTime[num_uarts] _empty_at;
__gshared bool[num_uarts] _fifo_empty;

uint read(uint id, uint reg)
    => reg_read(hardware[id].base + reg);

void write(uint id, uint reg, uint value)
{
    reg_write(hardware[id].base + reg, value);
}

uint divisor(uint baud) pure
{
    immutable ulong d = baud ? (ulong(xtal_hz) + baud / 2) / baud : 0;
    return d >= 2 && d <= 0x1_0000 && uart_rate_close(baud, xtal_hz, d) ? cast(uint)d : 0;
}

void clock_enable(uint id)
{
    auto guard = irq_critical();
    immutable port = &hardware[id];
    sys_write(source_register, sys_read(source_register) & ~(source_mask << port.source_shift));
    sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) | 1u << port.clock_bit);
}

version (BK7239N)
{
    enum ubyte no_pin = ubyte.max;

    // What each port holds while open. Early boot and fault output need the console's always.
    __gshared ubyte[num_uarts] _tx_pin = [ hardware[0].tx_pin, no_pin, no_pin, no_pin ];
    __gshared ubyte[num_uarts] _rx_pin = [ hardware[0].rx_pin, no_pin, no_pin, no_pin ];

    ubyte tx_pin(uint id) => _tx_pin[id];
    ubyte rx_pin(uint id) => _rx_pin[id];

    ubyte wanted_tx(uint id, ref const UartConfig cfg) => cfg.tx_gpio == no_pin ? hardware[id].tx_pin : cfg.tx_gpio;
    ubyte wanted_rx(uint id, ref const UartConfig cfg) => cfg.rx_gpio == no_pin ? hardware[id].rx_pin : cfg.rx_gpio;

    bool pins_available(uint id, ref const UartConfig cfg)
    {
        immutable tx = wanted_tx(id, cfg), rx = wanted_rx(id, cfg);
        // Found on the board: no UART sends through pads 14, 17 and 21, or receives through 21.
        if (tx >= num_gpio || rx >= num_gpio || tx == rx || tx == 14 || tx == 17 || tx == 21 || rx == 21)
            return false;
        if (id == 0)
            return tx == _tx_pin[0] && rx == _rx_pin[0];
        foreach (other; 0 .. num_uarts)
        {
            if (other != id && (tx == _tx_pin[other] || tx == _rx_pin[other] || rx == _tx_pin[other] || rx == _rx_pin[other]))
                return false;
        }
        return true;
    }

    void claim_pins(uint id, ref const UartConfig cfg)
    {
        _tx_pin[id] = wanted_tx(id, cfg);
        _rx_pin[id] = wanted_rx(id, cfg);
    }

    void free_pins(uint id)
    {
        _tx_pin[id] = _rx_pin[id] = no_pin;
    }
}
else
{
    ubyte tx_pin(uint id) => hardware[id].tx_pin;
    ubyte rx_pin(uint id) => hardware[id].rx_pin;
    bool pins_available(uint, ref const UartConfig) => true;
    void claim_pins(uint, ref const UartConfig) {}
    void free_pins(uint) {}
}

void route_pins(uint id)
{
    immutable port = &hardware[id];
    gpio_set_function(tx_pin(id), port.tx_function, Pull.up);
    gpio_set_function(rx_pin(id), port.rx_function, Pull.up);
}

void configure(uint id, ref const UartConfig cfg)
{
    enum uint tx_enable = 1 << 0, rx_enable = 1 << 1, parity_enable = 1 << 5, parity_odd = 1 << 6, two_stop = 1 << 7;

    write(id, Reg.control, 1);
    write(id, Reg.config, 0);
    write(id, Reg.fifo_config, fifo_depth / 2 | rx_threshold(cfg) << 8 | gap_setting(cfg) << 16);
    write(id, Reg.flow_config, 0);
    write(id, Reg.wake_config, 0);
    write(id, Reg.int_enable, 0);
    write(id, Reg.int_status, read(id, Reg.int_status));

    uint config = tx_enable | rx_enable | (cfg.data_bits - 5) << 3 | (divisor(cfg.baud_rate) - 1) << 8;
    if (cfg.parity != Parity.none)
        config |= parity_enable | (cfg.parity == Parity.odd ? parity_odd : 0);
    if (cfg.stop_bits == StopBits.two)
        config |= two_stop;
    write(id, Reg.config, config);
}

uint rx_threshold(ref const UartConfig cfg)
{
    immutable uint chars = uart_rx_chars(cfg);
    return chars < fifo_depth / 2 ? chars : fifo_depth / 2;
}

// The quiet line before the idle interrupt, measured on both chips. The vendor names the bare powers of two.
uint gap_bits(uint setting) pure
    => 16 + (32 << setting);

uint gap_setting(ref const UartConfig cfg) pure
{
    uint setting;
    while (setting < 3 && gap_bits(setting) < uart_rx_gap_bits(cfg))
        ++setting;
    return setting;
}

UartRxTiming line_timing(uint id, ref const UartConfig cfg)
{
    _char_ticks[id] = cast(uint)usecs(uart_chars_us(cfg, 1) + 1).ticks;
    return UartRxTiming(uart_chars_us(cfg, rx_threshold(cfg)), uart_gap_tenths(cfg, gap_bits(gap_setting(cfg))));
}

// Caller holds interrupts off, or runs in the ISR.
void tx_fill(uint id)
{
    while (read(id, Reg.fifo_status) & fifo_writable)
    {
        const(ubyte)[] bytes = _ports.tx_bytes(id);
        if (!bytes.length)
            break;
        size_t n;
        while (n < bytes.length && (read(id, Reg.fifo_status) & fifo_writable))
            write(id, Reg.fifo_port, bytes[n++]);
        _fifo_empty[id] = false;
        _ports.tx_advance(id, n);
    }
    immutable enabled = read(id, Reg.int_enable) & ~int_tx_level;
    write(id, Reg.int_enable, enabled | (_ports.tx_queued(id) ? int_tx_level : 0));
}

// Nothing shows the character still shifting, so the FIFO must have stood empty for a character time.
bool tx_idle(uint id)
{
    if (!(read(id, Reg.fifo_status) & fifo_empty))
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

void uart_isr(uint irq)
{
    uint id;
    while (irq != hardware[id].irq)
        ++id;

    immutable uint status = read(id, Reg.int_status);
    write(id, Reg.int_status, status);
    if (status & int_overflow)
        _ports.error(id, UartError.overrun);
    if (status & int_parity)
        _ports.error(id, UartError.parity);
    if (status & int_stop)
        _ports.error(id, UartError.framing);
    bool received;
    while (read(id, Reg.fifo_status) & fifo_readable)
    {
        _ports.receive(id, cast(ubyte)(read(id, Reg.fifo_port) >> 8));
        received = true;
    }
    if (status & int_rx_idle)
        _ports.gap(id);
    if (received || (status & (int_rx_idle | int_errors)))
        _ports.notify(id);
    if (read(id, Reg.int_enable) & int_tx_level)
        tx_fill(id);
}

unittest
{
    assert(divisor(115_200) == (xtal_hz + 57_600) / 115_200 && divisor(2_000_000) == xtal_hz / 2_000_000);
    assert(divisor(xtal_hz / 0x1_0000 + 1) && !divisor(xtal_hz / 0x1_0000 - 1), "the divisor has 16 bits");
}
