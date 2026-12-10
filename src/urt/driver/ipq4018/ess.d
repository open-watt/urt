module urt.driver.ipq4018.ess;

import urt.driver.ethernet : EthLinkInfo, EthSpeed;
import urt.driver.timer : mtime_freq_hz, mtime_read;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum uint num_front_ports = 5;

// The ESS is a QCA8337-family core: port 0 is the CPU and ports 1 to 5 are the QCA8075's. A forwarding domain
// is a set of port lookup members, and every domain shares the one address table.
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

    // Nothing forwards until every port's members are in place.
    foreach (port; 0 .. num_ports)
        update(port_lookup + lookup_stride * port, lookup_state, 0);
    if (!address_table(atu_flush))
        return false;
    write(fw_ctrl1, all_ports * 0x0101_0101);
    update(port_lookup, lookup_fields, front_ports | lookup_forward);
    foreach (port; 0 .. num_front_ports)
    {
        program_lookup(port, members(_groups, port), _groups[port] != 0);
        update(port_status + 4 * ess_port(port), 0, mac_auto | mac_enable);
    }
    return true;
}

// Applies now when live, else at the next ess_init().
bool ess_set_port_groups(scope const(ubyte)[] groups, bool live)
{
    uint changed;
    foreach (i, group; groups)
        if (group != _groups[i])
            changed |= 1u << i;
    ubyte[num_front_ports] old = _groups;
    _groups[] = groups[];
    if (!changed || !live)
        return true;

    // Through the change a port keeps only the members both its old and new domain hold, and a port changing domain stops learning.
    foreach (port; 0 .. num_front_ports)
        program_lookup(port, members(old, port) & members(_groups, port), !(changed & (1u << port)) && _groups[port] != 0);
    bool flushed = true;
    foreach (port; 0 .. num_front_ports)
        if (changed & (1u << port))
            flushed &= address_table(atu_flush_port | atu_port_enable | (ess_port(port) << atu_port_shift));
    foreach (port; 0 .. num_front_ports)
        program_lookup(port, members(_groups, port), _groups[port] != 0);
    return flushed;
}

// Each port MAC follows the PSGMII in-band status of its PHY.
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

enum uint atu_func = 0x60c, atu_busy = 1u << 31;
enum uint atu_flush = 1, atu_flush_port = 5, atu_port_enable = 1 << 14, atu_port_shift = 8;

// Destinations of unknown unicast, unknown multicast, broadcast and IGMP, a byte each; the ingress port's members mask them.
enum uint fw_ctrl1 = 0x624;

enum uint port_lookup = 0x660, lookup_stride = 12;
enum uint lookup_members = 0x7f, lookup_vlan_mode = 3 << 8, lookup_state = 7 << 16, lookup_forward = 4 << 16, lookup_learn = 1 << 20;
enum uint lookup_fields = lookup_members | lookup_vlan_mode | lookup_state | lookup_learn;

enum uint hol_ctrl0 = 0x970, hol_ctrl1 = 0x974;

__gshared ubyte[num_front_ports] _groups;

uint members(ref const ubyte[num_front_ports] groups, uint port)
{
    uint mask = 1 << cpu_port;
    if (groups[port])
        foreach (other; 0 .. num_front_ports)
            if (other != port && groups[other] == groups[port])
                mask |= 1u << ess_port(other);
    return mask;
}

void program_lookup(uint port, uint mask, bool learn)
{
    update(port_lookup + lookup_stride * ess_port(port), lookup_fields, mask | lookup_forward | (learn ? lookup_learn : 0));
}

bool address_table(uint command)
{
    if (!address_table_idle())
        return false;
    write(atu_func, atu_busy | command);
    return address_table_idle();
}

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
