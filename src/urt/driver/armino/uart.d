module urt.driver.armino.uart;

import urt.driver.uart : DriveMode, FlowControl, Parity, StopBits, UartConfig, UartCounters, UartError, UartRxCallback,
    UartTxCallback;
import urt.mem.page : Page;

nothrow @nogc:

enum num_uarts = 3;
enum uint uart_drive_modes = 1 << DriveMode.interrupt;
enum uint uart_data_bits = 0xF << 5;
enum uint uart_parities = 1 << Parity.none | 1 << Parity.even | 1 << Parity.odd;
enum uint uart_stop_bits = 1 << StopBits.one | 1 << StopBits.two;
enum uint uart_flow_controls = 1 << FlowControl.none;
enum bool uart_has_rs485 = false;
enum bool uart_has_pin_select = false;
enum bool uart_reports_rx_gap = false;

bool uart_hw_open(uint id, ref const UartConfig cfg, UartRxCallback rx_cb, UartTxCallback tx_cb)
{
    assert(false, "TODO: armino uart_hw_open via bk_uart_init");
}

void uart_hw_close(uint id)
{
    assert(false, "TODO: armino uart_hw_close via bk_uart_deinit");
}

bool uart_hw_reconfigure(uint id, ref const UartConfig cfg)
{
    assert(false, "TODO: armino uart_hw_reconfigure");
}

bool uart_hw_send(uint id, Page* chain)
{
    assert(false, "TODO: armino uart_hw_send");
}

size_t uart_hw_write(uint id, const(void)[] data)
{
    assert(false, "TODO: armino uart_hw_write");
}

Page* uart_hw_rx_take(uint id)
{
    assert(false, "TODO: armino uart_hw_rx_take");
}

size_t uart_hw_tx_pending(uint id)
{
    assert(false, "TODO: armino uart_hw_tx_pending");
}

bool uart_hw_tx_done(uint id)
{
    assert(false, "TODO: armino uart_hw_tx_done");
}

UartCounters uart_hw_counters(uint id)
{
    assert(false, "TODO: armino uart_hw_counters");
}

UartError uart_hw_check_errors(uint id)
{
    assert(false, "TODO: armino uart_hw_check_errors");
}

void uart0_hw_puts(const(char)[] s)
{
    bk_uart_write_bytes(0, s.ptr, s.length);
}


private:

extern(C) int bk_uart_write_bytes(uint id, const(void)* data, size_t size);
