// BK7258 and BK7239N register model: UART1 with 128-byte FIFOs. TX raises below the FIFO threshold, RX at its own and on the idle
// line. The cycle counter moves with every register access, and an interrupt can arrive at any of them. Everything else
// is plain storage.
module fixture;

import model.cpu : deliver;
import model.line : Line, Registers;
import urt.driver.bk7258 : xtal_hz;
import urt.driver.bk7258.timer : bk7258_systick, mtime_read, timer_compare_arm;
import urt.driver.uart : UartError;

nothrow @nogc:

enum ubyte uart_port = 1;
enum ubyte other_port = 2;

static immutable uint[3] event_pins = [ 2, 3, 4 ];
enum bool event_pins_share_line = false;
enum uint output_pin = 10;
static immutable uint[2] batch_pins = [ 8, 9 ];
enum UartError line_errors = cast(UartError)(UartError.parity | UartError.framing);
enum bool shows_tx_busy = false;
enum bool programs_rx_gap = true;
enum bool keeps_bad_bytes = true;
enum bool has_links = false;
version (BK7239N)
{
    enum uint wrong_tx_pin = 14, alt_tx_pin = 2, alt_rx_pin = 3, alt_tx_function = 85, alt_rx_function = 84;
    uint pin_function(uint pin) => _regs.get(0x4483_0100 + pin * 4) >> 24;
}

void reset()
{
    import model.cpu : asserted, line_on, irq_on, storms;
    _regs.clear();
    _line = typeof(_line).init;
    _config = _fifo_config = _int_en = _latched = 0;
    asserted = &is_asserted;
    line_on[] = false;
    irq_on = true;
    storms = 0;
}

void rx(ubyte b, UartError err = UartError.none)
{
    if (!(_config & rx_enable))
        return;
    if (!_line.receive(b, 0))
        _latched |= rx_overflow;
    if (err & UartError.parity)
        _latched |= parity_err;
    if (err & UartError.framing)
        _latched |= stop_err;
    _since_idle = true;
    deliver();
}

void rx_overrun()
{
    _latched |= rx_overflow;
    deliver();
}

void line_idle()
{
    if (_since_idle)
        _latched |= rx_idle;
    _since_idle = false;
    deliver();
}

void tx_hold(bool hold) { _line.held = hold; }
void shift_busy(bool busy) { _line.busy = busy; }
const(ubyte)[] wire() => _line.sent_bytes;
void wire_clear() { _line.clear_wire(); }
uint tx_disabled_while_busy() => _line.disabled_while_busy;
uint tx_fifo_overflows() => _line.tx_overflows;

uint rx_gap_bits() => 16 + (32 << (_fifo_config >> 16 & 3));

uint programmed_baud()
{
    immutable ulong div = (_config >> 8 & 0xffff) + 1;
    return cast(uint)((ulong(xtal_hz) + div / 2) / div);
}

// Time passes on the line with no driver call: the shifter works and interrupts are delivered.
void run_line()
{
    foreach (_; 0 .. 20_000)
    {
        _line.step();
        deliver();
    }
}

void edge(uint, bool) {}
void edges_together(uint, uint) {}
bool input_enabled(uint) => false;
bool pin_level(uint) => false;

// SysTick has the lowest priority: whichever of its register accesses another interrupt lands on, the earlier deadline
// that one arms must hold.
void chip_contract()
{
    import model.cpu : line_on;
    import urt.driver.irq : irq_handler_set;

    reset();
    irq_handler_set(arming_line, &arm_earlier);
    line_on[arming_line] = true;
    bool arrived = true;
    for (uint at = 1; arrived; ++at)
    {
        timer_compare_arm(mtime_read() + 0x4000_0000);
        _arrives_in = at;
        bk7258_systick();
        arrived = _arrives_in == 0;
        _arrives_in = 0;
        assert(!arrived || _regs.get(systick_reload) <= earlier, "an earlier deadline survives the SysTick handler");
        assert(_regs.get(systick_control) == 7, "and the timer runs");
        assert(arrived || at > 4, "an interrupt can arrive within the handler");
    }
    irq_handler_set(arming_line, null);

    version (BK7239N)
        pin_contract();
}

uint mmio_read(size_t addr)
{
    pass_time();
    if (addr >= uart && addr < uart + 0x30)
        return uart_read(cast(uint)(addr - uart));
    if (addr == cycle_counter)
        return _cycles;
    return _regs.get(addr);
}

void mmio_write(size_t addr, uint value)
{
    pass_time();
    if (addr >= uart && addr < uart + 0x30)
        return uart_write(cast(uint)(addr - uart), value);
    _regs.set(addr, value);
}


private:

// Every pad carries any port's signals, so nothing but the driver keeps two ports off one.
version (BK7239N) void pin_contract()
{
    import urt.driver.uart;

    static uint pad(uint pin) => _regs.get(0x4483_0100 + pin * 4);
    enum uint pads = 24, console_tx = 11, console_rx = 10;

    reset();
    uint[pads] idle = void, held = void, now = void;
    foreach (i, ref p; idle)
        p = pad(cast(uint)i);

    Uart first, second;
    UartConfig cfg;
    cfg.tx_gpio = 2;
    cfg.rx_gpio = 3;
    assert(uart_open(first, 1, cfg));
    foreach (i, ref p; held)
        p = pad(cast(uint)i);
    assert(held[2] != idle[2] && held[3] != idle[3], "an open port takes the pads it was given");

    static immutable ubyte[2][9] taken = [ [ console_tx, 5 ], [ 5, console_tx ], [ console_rx, 5 ], [ 5, console_rx ],
        [ 2, 5 ], [ 5, 2 ], [ 3, 5 ], [ 5, 3 ], [ 5, 5 ] ];
    foreach (pair; taken)
    {
        cfg.tx_gpio = pair[0];
        cfg.rx_gpio = pair[1];
        assert(!uart_open(second, 3, cfg) && !second.is_open, "a pad the console or an open port holds is refused");
        foreach (i, ref p; now)
            p = pad(cast(uint)i);
        assert(now == held, "with every route left as it was");
    }

    uart_close(first);
    assert(pad(2) == idle[2] && pad(3) == idle[3], "a close lets its pads go");
    cfg.tx_gpio = 3;
    cfg.rx_gpio = 2;
    assert(uart_open(second, 3, cfg), "for another port to take");
    uart_close(second);
    cfg.tx_gpio = cfg.rx_gpio = ubyte.max;
    assert(uart_open(second, 3, cfg), "and a port given none has its own");
    assert(pad(12) != idle[12] && pad(13) != idle[13]);
    uart_close(second);
}

enum size_t uart = 0x4583_0000;
enum uint uart_line = 15;
enum size_t cycle_counter = 0xe000_1004, systick_control = 0xe000_e010, systick_reload = 0xe000_e014;
enum uint arming_line = 40, earlier = 10_000;

enum uint config = 0x10, fifo_config = 0x14, fifo_status = 0x18, fifo_port = 0x1c, int_enable = 0x20, int_status = 0x24;
enum uint tx_enable = 1 << 0, rx_enable = 1 << 1;
enum uint tx_need_write = 1 << 0, rx_need_read = 1 << 1, rx_overflow = 1 << 2, parity_err = 1 << 3, stop_err = 1 << 4,
    rx_idle = 1 << 6;
enum uint tx_empty = 1 << 17, wr_ready = 1 << 20, rd_ready = 1 << 21;

__gshared Registers _regs;
__gshared Line!(128, 128) _line;
__gshared uint _config, _fifo_config, _int_en, _latched, _cycles, _arrives_in;
__gshared bool _since_idle, _arming;

void pass_time()
{
    _cycles += 10;
    if (_arrives_in && !--_arrives_in)
    {
        _arming = true;
        deliver();
    }
}

void arm_earlier(uint)
{
    _arming = false;
    timer_compare_arm(mtime_read() + earlier);
}

uint status()
{
    uint s = _latched;
    if (_line.tx_count < (_fifo_config & 0xff))
        s |= tx_need_write;
    if (_line.rx_count >= (_fifo_config >> 8 & 0xff))
        s |= rx_need_read;
    return s;
}

bool is_asserted(uint line)
    => (line == uart_line && (status() & _int_en) != 0) || (line == arming_line && _arming);

uint uart_read(uint off)
{
    switch (off)
    {
        case config:      return _config;
        case fifo_config: return _fifo_config;
        case fifo_status:
            _line.step();
            return _line.tx_count | _line.rx_count << 8 | (_line.tx_count ? 0 : tx_empty)
                | (_line.tx_full ? 0 : wr_ready) | (_line.rx_count ? rd_ready : 0);
        case fifo_port:   return _line.pop() << 8;
        case int_enable:  return _int_en;
        case int_status:  return status();
        default:          return _regs.get(uart + off);
    }
}

void uart_write(uint off, uint value)
{
    switch (off)
    {
        case config:
            if ((_config & tx_enable) && !(value & tx_enable))
                _line.tx_disable();
            _config = value;
            break;
        case fifo_config: _fifo_config = value; break;
        case fifo_port:
            if (_config & tx_enable)
                _line.put(cast(ubyte)value);
            break;
        case int_enable:  _int_en = value; break;
        case int_status:  _latched &= ~value; break;
        default:          _regs.set(uart + off, value);
    }
}
