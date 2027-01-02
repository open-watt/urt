module urt.driver.ipq6010.ppe;

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.ipq6010.datapath : set_port_clocks;
import urt.driver.qualcomm.ethernet : num_front_ports, num_trunks;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

void ppe_init()
{
    // Frames to the reserved bridge addresses, 01-80-C2-00-00-00 to -0F, are redirected to the CPU.
    foreach (last; 0 .. 16)
    {
        write(rfdb_tbl + 8 * last, 0xc200_0000 | last);
        write(rfdb_tbl + 8 * last + 4, rfdb_valid | 0x0180);
    }
    write(app_ctrl, app_valid | app_rfdb | (0xffff << app_rfdb_shift));
    write(app_ctrl + 4, 0);
    write(app_ctrl + 8, app_ports | (front_ports << app_ports_shift) | app_bypass_stp | app_redirect);
    update(l2_global_conf, 0, learning_enable | ageing_enable);
    foreach (port; 0 .. num_front_ports + 1)
        update(cst_state + 4 * port, stp_state, stp_forwarding);
    ppe_join_ports(false);
    foreach (port; 0 .. num_front_ports)
        ppe_set_mac(port, false, EthLinkInfo.init);
}

// Joined, every port learns and forwards to all the others in one VSI. Apart, each front port and the CPU only reach
// each other.
void ppe_join_ports(bool join)
{
    update(port_bridge_ctrl, bridge_learning | bridge_isolation | bridge_tx, (join ? learning : 0) | (all_ports << 8) | bridge_tx);
    foreach (port; 0 .. num_front_ports)
    {
        immutable peers = join ? front_ports & ~(1u << ppe_port(port)) : 0;
        ppe_set_domain(port, peers);
        ppe_set_peers(port, peers, join);
    }
    if (join)
        set_port_vsi(0, first_vsi);
}

void ppe_set_peers(uint port, uint peers, bool learn)
{
    update(port_bridge_ctrl + 4 * ppe_port(port), bridge_learning | bridge_isolation | bridge_tx, (learn ? learning : 0) | (members(port, peers) << 8) | bridge_tx);
}

// Each trunk is a mask of its ports. The switch picks the port a frame leaves by from its MAC and IP addresses and its
// TCP or UDP ports.
void ppe_set_trunks(ref const ubyte[num_trunks] trunks)
{
    write(trunk_hash_field, trunk_hash_flow);
    foreach (port; 1 .. num_front_ports + 1)
        write(port_trunk_id + 4 * port, 0);
    foreach (uint i, ports; trunks)
    {
        // The hash picks one of eight slots, so the ports repeat to fill them.
        uint slots;
        for (uint slot, port; ports && slot < 8; port = (port + 1) % 8)
        {
            if (ports & (1u << port))
                slots |= port << (4 * slot++);
        }
        write(trunk_filter + 4 * i, ports);
        write(trunk_member + 4 * i, slots);
        foreach (port; 1 .. num_front_ports + 1)
        {
            if (ports & (1u << port))
                write(port_trunk_id + 4 * port, trunk_enable | (i << 1));
        }
    }
}

// The peers here are all the other ports of the group, also those of the port's own trunk.
void ppe_set_domain(uint port, uint peers)
{
    uint first = port;
    foreach_reverse (other; 0 .. port)
    {
        if (peers & (1u << ppe_port(other)))
            first = other;
    }
    immutable entry = vsi_tbl + 0x10 * (first_vsi + first);
    immutable ports = members(port, peers) * 0x0101_0101;
    immutable current = read(entry + 4);
    immutable control = (current & ~learning) | (peers ? learning : 0);
    if (read(entry) != ports || control != current)
    {
        write(entry, ports);
        write(entry + 4, control);
    }
    set_port_vsi(ppe_port(port), first_vsi + first);
}

bool ppe_flush_addresses(uint)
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

void ppe_set_mac(uint port, bool up, const ref EthLinkInfo info)
{
    immutable gmac = mac_base + 0x200 * (ppe_port(port) - 1);
    if (up)
    {
        set_port_clocks(ppe_port(port), info.speed);
        update(gmac + mac_speed, mac_speed_mask, info.speed);
    }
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
enum uint fdb_result_count_shift = 5, fdb_result_count = 0xf, fdb_fifo_depth = 8;
enum uint fdb_entry_valid = 1 << 16, fdb_lookup_valid = 1 << 17;
enum uint fdb_port_destination = 2 << 3, fdb_hit_age = 2 << 9;

enum uint rfdb_tbl = 0x061000, rfdb_valid = 1 << 16;
enum uint app_ctrl = 0x061400, app_valid = 1 << 0, app_rfdb = 1 << 1, app_rfdb_shift = 2;
enum uint app_ports = 1 << 2, app_ports_shift = 3, app_bypass_stp = 1 << 12, app_redirect = 3 << 15;
enum uint l2_global_conf = 0x060038, learning_enable = 1 << 6, ageing_enable = 1 << 7;
enum uint trunk_hash_field = 0x002068, trunk_hash_flow = 0x7e;
enum uint trunk_filter = 0x060050, trunk_member = 0x060060, port_trunk_id = 0x060600, trunk_enable = 1;
static assert(num_trunks <= 2);
enum uint cst_state = 0x060100, stp_state = 3, stp_forwarding = 3;
enum uint port_bridge_ctrl = 0x060300;
enum uint bridge_learning = 0x3f, bridge_isolation = 0xff << 8, bridge_tx = 1 << 16;

// New address and station move learning, at the same bits of a VSI's second word and PORT_BRIDGE_CTRL.
enum uint learning = (1 << 0) | (1 << 3);

// RouterBOOT keeps VSIs 2 to 5; front port n owns VSI first_vsi + n, and a group uses its lowest port's.
enum uint vsi_tbl = 0x061800, first_vsi = 6;
enum uint l3_vp_port_tbl = 0x201000, vp_vsi_valid = 1 << 9, vp_vsi = 0x1f << 10;

enum uint cpu_mask = 1, all_ports = (1 << (num_front_ports + 1)) - 1, front_ports = all_ports & ~cpu_mask;

uint members(uint port, uint peers)
    => cpu_mask | (1u << ppe_port(port)) | peers;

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
