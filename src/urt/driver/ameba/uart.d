module urt.driver.ameba.uart;

import urt.driver.uart : DriveMode, FlowControl, Parity, StopBits, UartConfig, UartCounters, UartError, UartRxCallback,
    UartTxCallback;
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

bool uart_hw_init(uint id, UartConfig cfg)
{
    if (id >= num_uarts)
        return false;
    if (!_console_open)
    {
        serial_init(&_console, log_uart_tx, log_uart_rx);
        _console_open = true;
    }
    serial_baud(&_console, cfg.baud_rate);
    return true;
}

bool uart_hw_open(uint id, ref const UartConfig cfg, UartRxCallback rx_cb, UartTxCallback tx_cb)
{
    assert(false, "TODO: ameba uart open (serial_irq_handler rx path)");
}

void uart_hw_close(uint id)
{
    assert(false, "TODO: ameba uart close");
}

bool uart_hw_send(uint id, Page* chain)
{
    assert(false, "TODO: ameba uart send");
}

size_t uart_hw_write(uint id, const(void)[] data)
{
    assert(false, "TODO: ameba uart write");
}

Page* uart_hw_rx_take(uint id)
{
    assert(false, "TODO: ameba uart rx");
}

bool uart_hw_reconfigure(uint id, ref const UartConfig cfg)
{
    assert(false, "TODO: ameba uart reconfigure");
}

size_t uart_hw_tx_pending(uint id)
{
    assert(false, "TODO: ameba uart tx pending");
}

UartCounters uart_hw_counters(uint id)
{
    assert(false, "TODO: ameba uart counters");
}

UartError uart_hw_check_errors(uint id)
{
    assert(false, "TODO: ameba uart errors");
}

bool uart_hw_tx_done(uint id)
{
    assert(false, "TODO: ameba uart tx done");
}

void uart0_hw_puts(const(char)[] s)
{
    if (!_console_open)
        return;
    foreach (c; s)
        serial_putc(&_console, c);
}

int uart0_hw_getc()
{
    if (!_console_open || !serial_readable(&_console))
        return -1;
    return serial_getc(&_console);
}

private:

// PinName values for the log UART pins (PA_7 / PA_8).
enum uint log_uart_tx = 7;
enum uint log_uart_rx = 8;

// Opaque storage for ambd_sdk serial_t; the SDK struct is smaller than this.
struct serial_t
{
    void*[16] opaque;
}

__gshared serial_t _console;
__gshared bool _console_open;

extern(C) void serial_init(serial_t* obj, uint tx, uint rx);
extern(C) void serial_baud(serial_t* obj, int baudrate);
extern(C) void serial_putc(serial_t* obj, int c);
extern(C) int serial_getc(serial_t* obj);
extern(C) int serial_readable(serial_t* obj);
