module urt.driver.ipq4018.ess;

import urt.driver.ethernet : EthLinkInfo, EthSpeed;
import urt.driver.qualcomm.ethernet : num_front_ports, num_trunks;
import urt.driver.timer : mtime_freq_hz, mtime_read;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

// The switch leaves reset with every port joined, and would forward from the moment the PHYs link.
void ess_block_ports()
{
    foreach (port; 0 .. num_ports)
        update(port_lookup + lookup_stride * port, lookup_state, 0);
}

bool ess_init()
{
    // RouterBOOT allocates the switch queues after the ring bases load.
    write(port_status, cpu_mac);
    foreach (port; 0 .. num_ports)
    {
        write(hol_ctrl0 + 8 * port, port == cpu_port || port == 5 ? 0x1e44_4444 : 0x1e00_4444);
        write(hol_ctrl1 + 8 * port, 0x1c6);
    }
    immutable start = mtime_read();
    while (mtime_read() - start < mtime_freq_hz / 1000) {}
    write(port_status, cpu_mac | mac_enable);
    update(module_en, 0, mib_enable);

    if (!address_table(atu_flush))
        return false;
    // Frames to the reserved bridge addresses, 01-80-C2-00-00-00 to -0F, are redirected to the CPU.
    foreach (last; 0 .. 16)
    {
        write(reserved_table + 16 * last, 0xc200_0000 | last);
        write(reserved_table + 16 * last + 4, reserved_redirect | (1 << (reserved_ports_shift + cpu_port)) | 0x0180);
        write(reserved_table + 16 * last + 8, reserved_valid);
    }
    // Without this the switch ignores the jack a transmit descriptor names, and looks the address up instead.
    update(cpu_header_ctrl, header_rx, header_rx_all);
    update(fw_ctrl0, 0, cpu_port_enable);
    write(fw_ctrl1, all_ports * 0x0101_0101);
    ess_join_ports(false);
    foreach (port; 0 .. num_front_ports)
        update(port_status + 4 * ess_port(port), 0, mac_auto | mac_enable);
    return true;
}

// Joined, every port forwards to all the others and learns. Apart, each front port and the CPU only reach each other.
void ess_join_ports(bool join)
{
    foreach (port; 0 .. num_ports)
    {
        immutable members = join || port == cpu_port ? all_ports & ~(1 << port) : 1 << cpu_port;
        update(port_lookup + lookup_stride * port, lookup_fields, members | lookup_forward | (join ? lookup_learn : 0));
    }
}

void ess_set_peers(uint port, uint peers, bool learn)
{
    update(port_lookup + lookup_stride * ess_port(port), lookup_fields, (1 << cpu_port) | peers | lookup_forward | (learn ? lookup_learn : 0));
}

// Each trunk is a mask of its ports. The switch picks the port a frame leaves by from its MAC and IP addresses.
void ess_set_trunks(ref const ubyte[num_trunks] trunks)
{
    uint enabled, members;
    foreach (uint i, ports; trunks)
    {
        if (!ports)
            continue;
        enabled |= (trunk_enable | ports) << (8 * i);
        uint shift = 16 * i;
        foreach (port; 0 .. num_ports)
        {
            if (ports & (1u << port))
            {
                members |= (trunk_member_valid | port) << shift;
                shift += 4;
            }
        }
    }
    write(trunk_hash, trunk_hash_addresses);
    write(trunk_ctrl0, 0);
    write(trunk_ctrl1, members);
    write(trunk_ctrl0, enabled);
}

bool ess_flush_addresses(uint ports)
{
    foreach (port; 0 .. num_ports)
    {
        if ((ports & (1u << port)) && !address_table(atu_flush_port | atu_port_enable | (port << atu_port_shift)))
            return false;
    }
    return true;
}

bool ess_port_link(uint port, out EthLinkInfo info)
{
    immutable status = read(port_status + 4 * ess_port(port));
    immutable speed = status & mac_speed;
    if (!(status & mac_link_up) || speed > EthSpeed.s1000m)
        return false;
    info = EthLinkInfo(cast(EthSpeed)speed, (status & mac_full_duplex) != 0);
    return true;
}

// The hAP ac2 wires its jacks in reverse: ether1 is ESS port 5. The mapping is its own inverse.
uint ess_port(uint front)
    => num_front_ports - front;

private:

enum size_t ess_base = 0x0c00_0000;

enum uint num_ports = num_front_ports + 1, cpu_port = 0;
enum uint all_ports = (1 << num_ports) - 1, front_ports = all_ports & ~(1 << cpu_port);

enum uint module_en = 0x30, mib_enable = 1;

enum uint port_status = 0x7c;
enum uint mac_speed = 3, mac_enable = 3 << 2, mac_flow = 3 << 4, mac_full_duplex = 1 << 6, mac_link_up = 1 << 8, mac_auto = 1 << 9;
enum uint cpu_mac = EthSpeed.s1000m | mac_flow | mac_full_duplex;

enum uint cpu_header_ctrl = 0x9c, header_rx = 3 << 2, header_rx_all = 2 << 2;

enum uint trunk_hash = 0x270, trunk_hash_addresses = 0xf;

enum uint atu_func = 0x60c, atu_busy = 1u << 31;
enum uint atu_flush = 1, atu_flush_port = 5, atu_port_enable = 1 << 14, atu_port_shift = 8;

enum uint fw_ctrl0 = 0x620, cpu_port_enable = 1 << 10;

// Flood destinations of unknown unicast, unknown multicast, broadcast and IGMP, a byte each.
enum uint fw_ctrl1 = 0x624;

enum uint port_lookup = 0x660, lookup_stride = 12;
enum uint lookup_members = 0x7f, lookup_vlan_mode = 3 << 8, lookup_state = 7 << 16, lookup_forward = 4 << 16, lookup_learn = 1 << 20;
enum uint lookup_fields = lookup_members | lookup_vlan_mode | lookup_state | lookup_learn;

// Control 0 enables each trunk and names its ports, a byte each; control 1 lists the ports of trunks 0 and 1.
enum uint trunk_ctrl0 = 0x700, trunk_enable = 1 << 7, trunk_ctrl1 = 0x704, trunk_member_valid = 1 << 3;
static assert(num_trunks <= 2);

enum uint hol_ctrl0 = 0x970, hol_ctrl1 = 0x974;

enum uint reserved_table = 0x3c000, reserved_redirect = 1 << 30, reserved_ports_shift = 16, reserved_valid = 1;

bool address_table(uint command)
{
    if (!address_table_idle())
        return false;
    write(atu_func, atu_busy | command);
    return address_table_idle();
}

pragma(inline, false)
bool address_table_idle()
{
    immutable start = mtime_read();
    while (read(atu_func) & atu_busy)
        if (mtime_read() - start >= mtime_freq_hz / 100)
            return false;
    return true;
}

uint read(uint offset) => volatileLoad(cast(uint*)(ess_base + offset));

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(ess_base + offset), value);
}

void update(uint offset, uint mask, uint value)
{
    immutable current = read(offset);
    immutable next = (current & ~mask) | value;
    if (next != current)
        write(offset, next);
}
