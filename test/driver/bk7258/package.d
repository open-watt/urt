// The parts of the BK7258 and BK7239N platform package the UART, GPIO and timer backends use.
module urt.driver.bk7258;

import core.volatile;

nothrow @nogc:

enum uint cpu_hz = 240_000_000;
version (BK7239N)
    enum uint xtal_hz = 40_000_000;
else
    enum uint xtal_hz = 26_000_000;
enum uint sys_base = 0x4401_0000;

enum SysReg : uint
{
    clock_div1 = 0x08,
    clock_div3 = 0x0a,
    clock_enable = 0x0c,
    power = 0x10,
    pin_function = 0x30,
}

uint reg_read(uint addr)
    => volatileLoad(cast(uint*)size_t(addr));

void reg_write(uint addr, uint value)
{
    volatileStore(cast(uint*)size_t(addr), value);
}

uint sys_read(uint reg)
    => reg_read(sys_base + reg * 4);

void sys_write(uint reg, uint value)
{
    reg_write(sys_base + reg * 4, value);
}
