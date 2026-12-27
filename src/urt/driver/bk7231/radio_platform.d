module urt.driver.bk7231.radio_platform;

version (BK7238Radio):

import urt.driver.bk7231.uart : uart_hw_tx_done, uart_hw_close;
import urt.driver.bk7231.reset : chip_reset;
import urt.driver.reset : ResetMark, reset_record_mark;
import urt.time : getTime, msecs;

nothrow @nogc:
extern(C):

// The production port has no manufacturing test session. Never transmit
// a continuous test waveform in response to a temperature callback.
__gshared uint g_rxsens_start;
__gshared uint gtest_mode;
__gshared uint g_single_carrier;
uint get_ate_mode_state() => 0;
uint evm_via_mac_is_start() => 0;
int do_evm(void*, int, int, char**) => -1;
void evm_via_mac_evt(int)
{
    assert(0, "Unexpected factory EVM event");
}

// The vendor names the first serial port UART1. The low-power path
// consults it even when logging is redirected to the uRT console.
__gshared int uart_print_port = 1;

uint uart_wait_tx_over()
{
    immutable until = getTime() + msecs(250);
    while (!uart_hw_tx_done(0) || !uart_hw_tx_done(1))
        if (getTime() >= until)
            break;
    return 0;
}

void uart1_exit()
{
    uart_hw_close(0);
}

// The only caller is recovery from a failed power-save wake. Use the
// native watchdog path because uRT owns the watchdog device.
noreturn bk_misc_update_set_type(uint cause)
{
    reset_record_mark(cause == 1 ? ResetMark.deliberate : ResetMark.crashed);
    chip_reset();
}


// The RF PLL sequence in ble_ctrl requires three 100 us settling delays.
// Timer0 keeps counting while calibration masks interrupts.
void Delay_us(int microseconds)
{
    import urt.time : usecs;
    if (microseconds <= 0)
        return;
    immutable until = getTime() + usecs(microseconds);
    while (getTime() < until)
    {}
}
