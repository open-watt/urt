module urt.driver.ipq6010.ppe;

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.qualcomm.ethernet : num_front_ports;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

void ppe_init()
{
    update(l2_global_conf, 0, learning_enable | ageing_enable);
    foreach (port; 0 .. num_front_ports + 1)
        update(cst_state + 4 * port, stp_state, stp_forwarding);
    update(port_bridge_ctrl, bridge_learning | bridge_isolation | bridge_tx, (all_ports << 8) | bridge_tx);
    immutable ubyte[num_front_ports] standalone;
    program_domains(standalone);
    foreach (port; 0 .. num_front_ports)
    {
        ppe_set_mac(port, false, EthLinkInfo.init);
        set_bridge(port, members(standalone, port), false);
    }
}

bool ppe_set_port_groups(ref const ubyte[num_front_ports] old, ref const ubyte[num_front_ports] next)
{
    foreach (port; 0 .. num_front_ports)
        set_bridge(port, members(old, port) & members(next, port), old[port] == next[port] && next[port] != 0);
    program_domains(next);
    immutable flushed = flush_addresses();
    foreach (port; 0 .. num_front_ports)
        set_bridge(port, members(next, port), next[port] != 0);
    return flushed;
}

void ppe_set_mac(uint port, bool up, const ref EthLinkInfo info)
{
    immutable gmac = mac_base + 0x200 * (ppe_port(port) - 1);
    if (up)
        update(gmac + mac_speed, mac_speed_mask, info.speed);
    update(gmac, mac_enable | mac_duplex, up ? mac_enable | (info.full_duplex ? mac_duplex : 0) : 0);
}

// The hAP ax2 wires its jacks in reverse: ether1 is PPE port 5. The mapping is its own inverse.
uint ppe_port(uint front)
    => num_front_ports - front;

private:

enum size_t ppe_base = 0x3a00_0000;

enum uint mac_base = 0x001000, mac_speed = 4;
enum uint mac_enable = 3, mac_duplex = 1 << 4, mac_speed_mask = 3;

enum uint fdb_op = 0x060008, fdb_op_result = 0x060020, fdb_rd_op_result_data = 0x060200, fdb_op_data = 0x060230;
enum uint fdb_flush = 4 << 5, fdb_all_hash_blocks = 3 << 8;
enum uint fdb_entry_valid = 1 << 16, fdb_lookup_valid = 1 << 17;
enum uint fdb_port_destination = 2 << 3, fdb_hit_age = 2 << 9;
enum uint fdb_result_count_shift = 5, fdb_result_count = 0xf, fdb_fifo_depth = 8;

enum uint l2_global_conf = 0x060038, learning_enable = 1 << 6, ageing_enable = 1 << 7;
enum uint cst_state = 0x060100, stp_state = 3, stp_forwarding = 3;
enum uint port_bridge_ctrl = 0x060300;
enum uint bridge_learning = 0x3f, bridge_isolation = 0xff << 8, bridge_tx = 1 << 16;

// New address and station move learning, at the same bits of a VSI's second word and PORT_BRIDGE_CTRL.
enum uint learning = (1 << 0) | (1 << 3);

// RouterBOOT keeps VSIs 2 to 5; front port n owns VSI first_vsi + n, and a group uses its lowest port's.
enum uint vsi_tbl = 0x061800, first_vsi = 6;
enum uint l3_vp_port_tbl = 0x201000, vp_vsi_valid = 1 << 9, vp_vsi = 0x1f << 10;

enum uint cpu_mask = 1, all_ports = (1 << (num_front_ports + 1)) - 1;

uint members(ref const ubyte[num_front_ports] groups, uint port)
{
    uint mask = cpu_mask | (1u << ppe_port(port));
    if (groups[port])
    {
        foreach (other; 0 .. num_front_ports)
        {
            if (groups[other] == groups[port])
                mask |= 1u << ppe_port(other);
        }
    }
    return mask;
}

void set_bridge(uint port, uint mask, bool learn)
{
    update(port_bridge_ctrl + 4 * ppe_port(port), bridge_learning | bridge_isolation | bridge_tx, (learn ? learning : 0) | (mask << 8) | bridge_tx);
}

void program_domains(ref const ubyte[num_front_ports] groups)
{
    foreach (port; 0 .. num_front_ports)
    {
        uint first = port;
        if (groups[port])
        {
            foreach_reverse (other; 0 .. port)
            {
                if (groups[other] == groups[port])
                    first = other;
            }
        }
        immutable entry = vsi_tbl + 0x10 * (first_vsi + first);
        immutable ports = members(groups, port) * 0x0101_0101;
        immutable current = read(entry + 4);
        immutable control = (current & ~learning) | (groups[port] ? learning : 0);
        if (read(entry) != ports || control != current)
        {
            write(entry, ports);
            write(entry + 4, control);
        }
        set_port_vsi(ppe_port(port), first_vsi + first);
    }
}

void set_port_vsi(uint port, uint vsi)
{
    immutable entry = l3_vp_port_tbl + 0x10 * port;
    immutable first = read(entry);
    immutable second = read(entry + 4);
    immutable last = read(entry + 8);
    immutable next = (second & ~(vp_vsi_valid | vp_vsi)) | vp_vsi_valid | (vsi << 10);
    if (next == second)
        return;
    write(entry, first);
    write(entry + 4, next);
    write(entry + 8, last);
}

bool flush_addresses()
{
    write(fdb_op_data, 0);
    write(fdb_op_data + 4, fdb_entry_valid | fdb_lookup_valid);
    write(fdb_op_data + 8, fdb_port_destination | fdb_hit_age);
    write(fdb_op, fdb_flush | fdb_all_hash_blocks);
    // The operation has no busy bit; qca-ssdk reads the result entry back before the status.
    foreach (i; 0 .. 3)
        read(fdb_rd_op_result_data + 4 * i);
    return ((read(fdb_op_result) >> fdb_result_count_shift) & fdb_result_count) <= fdb_fifo_depth;
}

uint read(uint offset) => volatileLoad(cast(uint*)(ppe_base + offset));

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(ppe_base + offset), value);
}

void update(uint offset, uint mask, uint value)
{
    immutable current = read(offset);
    immutable next = (current & ~mask) | value;
    if (next != current)
        write(offset, next);
}
