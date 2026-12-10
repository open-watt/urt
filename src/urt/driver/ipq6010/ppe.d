module urt.driver.ipq6010.ppe;

import urt.driver.ethernet : EthLinkInfo;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum uint num_front_ports = 5;

// Front port n is PPE port n + 1 and PPE port 0 is the CPU. A forwarding domain is one VSI holding its
// front ports and the CPU, so domains share no address lookup and every flood reaches the CPU.
void ppe_init()
{
    update(l2_global_conf, 0, learning_enable | ageing_enable);
    foreach (port; 0 .. num_front_ports + 1)
        update(cst_state + 4 * port, stp_state, stp_forwarding);
    update(port_bridge_ctrl, bridge_learning | bridge_isolation | bridge_tx, (all_ports << 8) | bridge_tx);
    foreach (port; 0 .. num_front_ports)
        ppe_set_mac(port, false, EthLinkInfo.init);
    program_domains();
}

bool ppe_set_port_groups(scope const(ubyte)[] groups)
{
    uint changed;
    foreach (i, group; groups)
        if (group != _groups[i])
            changed |= 1u << i;
    if (!changed)
        return true;

    // A port changing domain forwards only to the CPU until both domains are rewritten.
    foreach (i; 0 .. num_front_ports)
        if (changed & (1u << i))
            update(port_bridge_ctrl + 4 * (i + 1), bridge_learning | bridge_isolation, cpu_port << 8);
    _groups[] = groups[];
    program_domains();
    return flush_addresses();
}

void ppe_set_mac(uint port, bool up, const ref EthLinkInfo info)
{
    immutable gmac = mac_base + 0x200 * port;
    if (up)
        update(gmac + mac_speed, mac_speed_mask, info.speed);
    update(gmac, mac_enable | mac_duplex, up ? mac_enable | (info.full_duplex ? mac_duplex : 0) : 0);
}

private:

enum size_t ppe_base = 0x3a00_0000;

enum uint mac_base = 0x001000, mac_speed = 4;
enum uint mac_enable = 3, mac_duplex = 1 << 4, mac_speed_mask = 3;

enum uint fdb_op = 0x060008, fdb_op_result = 0x060020, fdb_read_result_data = 0x060200, fdb_op_data = 0x060230;
enum uint fdb_flush = 4 << 5, fdb_all_hash_blocks = 3 << 8;
enum uint fdb_entry_valid = 1 << 16, fdb_lookup_valid = 1 << 17;
enum uint fdb_port_destination = 2 << 3, fdb_dynamic = 2 << 9;
enum uint fdb_result_command = 0xf, fdb_result_count_shift = 5, fdb_result_count = 0xf, fdb_fifo_depth = 8;

enum uint l2_global_conf = 0x060038, learning_enable = 1 << 6, ageing_enable = 1 << 7;
enum uint cst_state = 0x060100, stp_state = 3, stp_forwarding = 3;
enum uint port_bridge_ctrl = 0x060300;
enum uint bridge_learning = 0x3f, bridge_isolation = 0xff << 8, bridge_tx = 1 << 16;

// New address and station move learning, at the same bits of a VSI's second word and PORT_BRIDGE_CTRL.
enum uint learning = (1 << 0) | (1 << 3);

// RouterBOOT keeps VSIs 2 to 5; front port n owns VSI first_vsi + n, and a group uses its lowest port's.
enum uint vsi_tbl = 0x061800, first_vsi = 6;
enum uint l3_vp_port_tbl = 0x201000, vp_vsi_valid = 1 << 9, vp_vsi = 0x1f << 10;

enum uint cpu_port = 1, all_ports = (1 << (num_front_ports + 1)) - 1;

__gshared ubyte[num_front_ports] _groups;

void program_domains()
{
    foreach (i; 0 .. num_front_ports)
    {
        uint members = cpu_port | (2u << i), first = i;
        if (_groups[i])
        {
            foreach_reverse (j; 0 .. num_front_ports)
            {
                if (_groups[j] != _groups[i])
                    continue;
                members |= 2u << j;
                first = j;
            }
        }
        immutable learn = _groups[i] ? learning : 0;
        immutable vsi = first_vsi + first;
        immutable entry = vsi_tbl + 0x10 * vsi;
        update(entry, uint.max, members * 0x0101_0101);
        update(entry + 4, learning, learn);
        set_port_vsi(i + 1, vsi);
        update(port_bridge_ctrl + 4 * (i + 1), bridge_learning | bridge_isolation | bridge_tx, learn | (members << 8) | bridge_tx);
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
    write(entry + 8, last); // Commits VP table writes.
}

// The flush takes every entry of every VSI, so the domains that did not change relearn.
bool flush_addresses()
{
    write(fdb_op_data, 0);
    write(fdb_op_data + 4, fdb_entry_valid | fdb_lookup_valid);
    write(fdb_op_data + 8, fdb_port_destination | fdb_dynamic);
    write(fdb_op, fdb_flush | fdb_all_hash_blocks);
    // The operation has no busy bit; qca-ssdk reads the result entry back before the status.
    foreach (i; 0 .. 3)
        read(fdb_read_result_data + 4 * i);
    immutable result = read(fdb_op_result);
    return (result & fdb_result_command) == 0 && ((result >> fdb_result_count_shift) & fdb_result_count) <= fdb_fifo_depth;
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
