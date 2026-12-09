module urt.driver.ipq4018.ess;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum uint mac_enable = (1u << 2) | (1u << 3);
enum uint mac_auto = 1u << 9;
enum uint mac_link_up = 1u << 8;
enum uint mac_full_duplex = 1u << 6;
enum uint mac_speed_mask = 3;

uint mac_status_register(uint switch_port) pure => 0x7c + switch_port * 4;

uint ess_read(uint offset) => volatileLoad(cast(uint*)(ess_base + offset));

void ess_write(uint offset, uint value)
{
    volatileStore(cast(uint*)(ess_base + offset), value);
}

private:

enum uint ess_base = 0x0c00_0000;
