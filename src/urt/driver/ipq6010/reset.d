module urt.driver.ipq6010.reset;

public import urt.driver.qualcomm.watchdog : chip_reset_cause, reports_watchdog_cause;

nothrow @nogc:

noreturn chip_reset()
{
    // Linux ipq6018.dtsi uses the SMC conduit for PSCI.
    asm nothrow @nogc
    {
        "msr daifset, #0xf; dsb sy; movz x0, #9; movk x0, #0x8400, lsl #16; smc #0"
            ::: "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "memory";
    }
    for (;;)
        wait_event();
}

private void wait_event()
{
    asm nothrow @nogc { "wfe"; }
}
