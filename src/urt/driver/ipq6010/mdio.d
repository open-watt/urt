module urt.driver.ipq6010.mdio;

import urt.driver.qualcomm.timer : GenericTimer;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

bool mdio_clock_running() => (volatileLoad(cast(uint*)gcc_mdio_ahb_cbcr) & clock_off) == 0;

// Callers serialize access to this controller. Each transfer selects its mode
// while idle and leaves the MDC settings from RouterBOOT intact.
bool mdio_read(const ref GenericTimer timer, uint phy, uint reg, out ushort data)
{
    if (!timer.frequency || phy > 31 || reg > 31 || !wait_idle(timer))
        return false;

    immutable mode = read(mode_reg);
    if (mode & clause45)
        write(mode_reg, mode & ~clause45);
    write(address_reg, phy << 8 | reg);
    write(command_reg, start_read);
    if (!wait_idle(timer))
        return false;

    data = cast(ushort)read(read_data_reg);
    return true;
}

private:

// IPQ6018 in Linux ipq6018.dtsi, gcc-ipq6018.c and mdio-ipq4019.c.
enum size_t gcc_mdio_ahb_cbcr = 0x0180_0000 + 0x58004;
enum size_t mdio_base = 0x0009_0000;
enum uint clock_off = 1u << 31;
enum uint mode_reg = 0x40, address_reg = 0x44, read_data_reg = 0x4c, command_reg = 0x50;
enum uint clause45 = 1 << 8, start_read = 1 << 8, busy = 1 << 16;

uint read(uint offset) => volatileLoad(cast(uint*)(mdio_base + offset));

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(mdio_base + offset), value);
}

bool wait_idle(const ref GenericTimer timer)
{
    immutable start = timer.read();
    immutable limit = timer.ticks_at(10_000_000);
    foreach (i; 0 .. 0x20000)
    {
        if (!(read(command_reg) & busy))
            return true;
        if (timer.read() - start >= limit)
            break;
    }
    return false;
}
