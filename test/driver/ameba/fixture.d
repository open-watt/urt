module fixture;

import model.cpu : asserted, deliver;
import model.line : Line;
import urt.driver.uart;
import urt.mem.page : Page;
import urt.mem.pagepool : page_free;

nothrow @nogc:

void console_contract()
{
    asserted = &pending;
    Uart u;
    UartConfig cfg;
    cfg.rx_latency_us = 1;
    cfg.rx_gap = 0;
    assert(uart_open(u, 0, cfg, &on_rx));
    assert(trigger == 4 && uart_rx_timing(u).latency_us == 347);
    assert(timeout == 10 && uart_rx_timing(u).gap == 10);
    cfg.rx_gap = 1;
    assert(uart_reconfigure(u, cfg) && timeout == 10 && uart_rx_timing(u).gap == 10);
    foreach (level; [4, 8])
    {
        cfg.rx_latency_us = level == 4 ? 350 : 750;
        cfg.rx_gap = cast(ubyte)(level == 4 ? 35 : 50);
        assert(uart_reconfigure(u, cfg));
        assert(trigger == level && timeout == cfg.rx_gap);
        assert(uart_rx_timing(u).gap == timeout);
        foreach (length; [1, level, level * 8])
        {
            calls = 0;
            foreach (i; 0 .. length)
                receive(cast(ubyte)i);
            assert((calls != 0) == (length >= level));
            uint received, ends;
            take(u, received, ends);
            assert(received < length && ends == 0);
            immutable before = calls;
            if (length == level)
            {
                assert(fifo.rx_count == 1);
                tx_ready = false;
                assert(uart_write(u, "x") == 1);
                tx_ready = true;
                deliver();
                assert(fifo.rx_count == 1 && tx_byte == 'x' && calls == before);
            }
            idle = true;
            deliver();
            take(u, received, ends);
            assert(received == length && ends == 1 && calls == before + 1);
        }
        foreach (i; 0 .. level - 1)
            receive(cast(ubyte)i);
        receive(0, 8);
        uint prefix, tags;
        take(u, prefix, tags);
        assert(prefix == level - 1 && !tags && fifo.rx_count == 1);
        line_pending = true;
        deliver();
        assert(!line_pending && fifo.rx_count == 1 && !uart_check_errors(u));
        idle = true;
        deliver();
        take(u, prefix, tags);
        assert(prefix == level - 1 && tags == 1 && !fifo.rx_count);
        assert(uart_check_errors(u) == UartError.framing && !uart_check_errors(u));
        receive(cast(ubyte)prefix);
        idle = true;
        deliver();
        take(u, prefix, tags);
        assert(prefix == level && tags == 2);
    }
    receive(0, 8 | 4 | 16);
    idle = true;
    deliver();
    assert(uart_check_errors(u) == (UartError.framing | UartError.parity | UartError.break_));
    assert(!uart_rx_take(u));
    errors = 2;
    deliver();
    assert(uart_check_errors(u) == UartError.overrun && uart_counters(u).overrun == 1);
    errors = 2;
    assert(uart_tx_done(u) && uart_tx_done(u));
    deliver();
    assert(uart_check_errors(u) == UartError.overrun && uart_counters(u).overrun == 2);
    errors = 2;
    uart0_puts("x");
    deliver();
    assert(uart_check_errors(u) == UartError.overrun && uart_counters(u).overrun == 3);
    receive(1);
    uart_close(u);
    assert(uart_open(u, 0, cfg, &on_rx));
    assert(!fifo.rx_count && !uart_rx_take(u));
    uart_close(u);
}

uint mmio_read(size_t address)
{
    switch (address - 0x48012000)
    {
        case 0x04: return enabled;
        case 0x08: return interrupt_id();
        case 0x14:
            immutable status = (tx_ready ? 0x60 : 0) | errors | (fifo.rx_count ? 1 : 0);
            errors = 0;
            line_pending = false;
            return status;
        case 0x24:
            idle = false;
            errors = fifo.head_err;
            return fifo.pop();
        case 0x40: return timeout << 16;
        case 0x54: return 0;
        default: assert(false);
    }
}

void mmio_write(size_t address, uint value)
{
    switch (address - 0x48012000)
    {
        case 0x04: enabled = value; break;
        case 0x24: tx_byte = value; break;
        case 0x40: timeout = value >> 16; break;
        case 0x54:
            if (value & 2)
                fifo.rx_clear();
            static immutable uint[4] levels = [1, 4, 8, 14];
            trigger = levels[value >> 6 & 3];
            break;
        default: assert(false);
    }
}

private:

__gshared Line!(16, 16) fifo;
__gshared uint enabled, trigger, timeout, calls;
__gshared bool idle, line_pending;
__gshared uint errors;
__gshared bool tx_ready = true;
__gshared uint tx_byte;

bool on_rx(Uart, UartCallbackContext)
{
    ++calls;
    return false;
}

void take(ref Uart u, ref uint received, ref uint ends)
{
    Page* page = uart_rx_take(u);
    if (!page)
        return;
    assert(!page.next);
    foreach (b; cast(const(ubyte)[])page.data)
    {
        assert(b == received);
        ++received;
    }
    UartBurst burst;
    for (auto bursts = UartBursts(page); bursts.next(burst); )
        if (burst.end)
            ++ends;
    page_free(page);
}

void receive(ubyte b, ubyte error = 0)
{
    assert(fifo.receive(b, error));
    deliver();
}

uint interrupt_id()
{
    if ((enabled & 4) && (line_pending || errors))
        return 6;
    if ((enabled & 1) && fifo.rx_count >= trigger)
        return 4;
    if ((enabled & 32) && idle && fifo.rx_count)
        return 12;
    if ((enabled & 2) && tx_ready)
        return 2;
    return 1;
}

bool pending(uint line) => line == 3 && interrupt_id() != 1;
