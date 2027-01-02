// The global clock controller. Offsets are from Linux's gcc-ipq4019.c and gcc-ipq6018.c.
module urt.driver.qualcomm.gcc;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

version (IPQ4018)
    enum uint branch_ena_vote = 0x06000;
else
    enum uint branch_ena_vote = 0x0b004;

enum uint clock_off = 1u << 31;

uint gcc(uint offset)
    => volatileLoad(cast(uint*)(gcc_base + offset));

void gcc(uint offset, uint value)
{
    volatileStore(cast(uint*)(gcc_base + offset), value);
}


private:

enum size_t gcc_base = 0x0180_0000;
