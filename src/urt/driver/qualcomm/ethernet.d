module urt.driver.qualcomm.ethernet;

import urt.driver.ethernet : EthernetConfig, EthLinkCallback, EthLinkEvent, EthLinkInfo, EthReadyCallback, EthRxCallback, EthRxInfo, EthSpeed, EthSwitchPort, eth_max_frame;
import urt.driver.qualcomm.timer : GenericTimer;

version (IPQ4018)
    import urt.driver.ipq4018.ports;
else version (IPQ6010)
    import urt.driver.ipq6010.ports;

nothrow @nogc:

enum uint num_ethernet = 1;
enum uint num_front_ports = 5;
enum bool has_eth_timestamp = false;
enum bool has_eth_gigabit = true;
enum bool has_eth_pin_select = false;
enum bool has_eth_tx_checksum = false;
enum bool has_eth_trunk = true;

// A trunk has two ports or more, and its group at least one other, so a trunk never exceeds the 4 ports an IPQ4018
// allows.
enum uint num_trunks = num_front_ports / 2;
static assert(num_front_ports <= 5);

// A pending chip finishes on its own and rings the ready callback; a failed one is retried by the next open or service.
enum SwitchStart : ubyte
{
    failed,
    pending,
    running,
}

const(char)[] eth_hw_switch_name(uint mac)
    => "switch0";

uint eth_hw_ports(uint mac)
    => num_front_ports;

bool eth_hw_open(uint mac, uint port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    if (!rx || (port < cpu_slot && !_regroup) || (!ensure_started() && _start == SwitchStart.failed))
        return false;
    _ports[port] = Port(rx, link, context);
    _ports[port].promiscuous = cfg.promiscuous;
    connect_ports();
    return true;
}

bool eth_hw_close(uint mac, uint port)
{
    _ports[port] = Port.init;
    if (port == cpu_slot)
    {
        if (_start == SwitchStart.running)
            join_ports(false);
        _flush_pending = all_switch_ports;
    }
    else
        _regroup();
    foreach (p; 0 .. cpu_slot + 1)
    {
        if (!_ports[p].rx && (_link_up & (1u << p)))
            set_link(p, false);
    }
    return true;
}

bool eth_hw_tx(uint mac, uint port, const(ubyte)[] frame, bool insert_checksum)
    => !insert_checksum && _start == SwitchStart.running && (_link_up & (1u << port)) && transmit(_timer, switch_port(port), frame);

bool eth_hw_checksum_insertable(uint mac, uint port, const(ubyte)[] frame)
    => false;

bool eth_hw_get_hardware_address(uint mac, uint port, ref ubyte[6] address)
    => false;

bool eth_hw_set_address(uint mac, uint port, ref const ubyte[6] address)
{
    _ports[port].address = address;
    return true;
}

bool eth_hw_set_promiscuous(uint mac, uint port, bool enable)
{
    _ports[port].promiscuous = enable;
    return true;
}

bool eth_hw_get_link(uint mac, uint port, ref EthLinkInfo info)
{
    info = _ports[port].link_info;
    return (_link_up & (1u << port)) != 0;
}

bool eth_hw_set_link_mode(uint mac, uint port, bool autonegotiate, EthSpeed speed, bool full_duplex)
    => false;

bool eth_hw_set_port_groups(uint mac, scope const(EthSwitchPort)[] ports)
{
    // Only reached from here, so a program that never groups ports links none of it.
    _regroup = &apply_groups;
    _groups[] = ports[];
    return apply_groups();
}

void eth_hw_set_ready_callback(EthReadyCallback callback)
{
    set_rx_ready(callback);
}

bool eth_hw_service(uint mac, size_t budget)
{
    version (IPQ6010)
    {
        if (_start == SwitchStart.running && tx_stalled(_timer))
            _start = SwitchStart.failed;
    }
    if (!ensure_started())
    {
        foreach (port; 0 .. cpu_slot + 1)
        {
            if (_link_up & (1u << port))
                set_link(port, false);
        }
        return false;
    }
    service_links();

    const EthRxInfo info;
    foreach (i; 0 .. budget)
    {
        uint source;
        bool consumed, restart;
        immutable length = poll_rx(_frame[], source, consumed, restart);
        if (restart)
        {
            _start = SwitchStart.failed;
            return true;
        }
        if (!consumed)
            return false;
        immutable port = front_port(source);
        if (port >= num_front_ports)
            continue;
        Port* p = &_ports[_ports[cpu_slot].rx ? cpu_slot : port];
        if (!length || !p.rx)
            ++p.drops;
        else if (p.promiscuous || (_frame[0] & 1) || _frame[0 .. 6] == p.address[])
            p.rx(p.context, _frame[0 .. length], info);
    }
    return budget != 0;
}

uint eth_hw_take_rx_drops(uint mac, uint port)
{
    immutable drops = _ports[port].drops;
    _ports[port].drops = 0;
    return drops;
}

private:

// The CPU's own port of the switch follows the front ports; switch_port() maps it to the switch's port 0.
enum uint cpu_slot = num_front_ports;
enum uint all_switch_ports = (1 << (num_front_ports + 1)) - 1;

struct Port
{
    EthRxCallback rx;
    EthLinkCallback link;
    void* context;
    uint drops;
    ubyte[6] address;
    EthLinkInfo link_info;
    bool promiscuous;
}

__gshared Port[num_front_ports + 1] _ports;
__gshared GenericTimer _timer;
__gshared ulong _links_polled;
align(8) __gshared ubyte[eth_max_frame] _frame;
__gshared EthSwitchPort[num_front_ports] _groups;
__gshared ubyte[num_front_ports] _applied;
__gshared uint _flush_pending;
__gshared ubyte _link_up;
__gshared SwitchStart _start;
__gshared bool function() nothrow @nogc _regroup;

bool ensure_started()
{
    if (_start != SwitchStart.running)
    {
        _timer = GenericTimer.from_cpu();
        _start = switch_start(_timer);
        if (_start == SwitchStart.running)
            connect_ports();
    }
    return _start == SwitchStart.running;
}

void connect_ports()
{
    if (!_ports[cpu_slot].rx)
    {
        if (_regroup)
            _regroup();
    }
    else if (_start == SwitchStart.running)
        join_ports(true);
}

bool apply_groups()
{
    // The open ports each port forwards to, as a mask of switch ports: its group without its own trunk.
    ubyte[num_front_ports] next, trunk;
    ubyte[num_trunks] trunks;
    uint used;
    foreach (uint port, ref peers; next)
    {
        foreach (other; 0 .. num_front_ports)
        {
            if (!_groups[port].group || _groups[other].group != _groups[port].group || !_ports[port].rx || !_ports[other].rx)
                continue;
            if (other == port || (_groups[port].trunk && _groups[other].trunk == _groups[port].trunk))
                trunk[port] |= 1 << switch_port(other);
            else
                peers |= 1 << switch_port(other);
        }
        if (!peers)
            trunk[port] = 0;
        immutable own = 1u << switch_port(port);
        // switch_port() counts down, so the highest bit is the trunk's first port.
        if ((trunk[port] & (own - 1)) && trunk[port] < own * 2)
            trunks[used++] = trunk[port];
    }
    if (_start != SwitchStart.running || (next == _applied && !_flush_pending))
        return true;
    // No port joins a new peer until every port has dropped the peers it is leaving.
    foreach (port; 0 .. num_front_ports)
    {
        immutable bit = 1u << switch_port(port);
        if (_applied[port] != next[port])
            _flush_pending |= bit;
        _applied[port] &= next[port];
        set_port_peers(port, _applied[port], _applied[port] && !(_flush_pending & bit));
    }
    version (IPQ6010)
    {
        foreach (port; 0 .. num_front_ports)
            set_port_domain(port, next[port] | trunk[port]);
    }
    set_trunks(trunks);
    if (!flush_addresses(_flush_pending))
        return false;
    _flush_pending = 0;
    foreach (port; 0 .. num_front_ports)
        set_port_peers(port, next[port], next[port] != 0);
    _applied = next;
    return true;
}

// TODO: no link interrupt is known for the QCA8075, so links are sampled when the MAC is serviced.
void service_links()
{
    immutable now = _timer.read();
    if (now - _links_polled < _timer.ticks_at(100_000_000))
        return;
    _links_polled = now;
    immutable joined = _ports[cpu_slot].rx !is null;
    if (_flush_pending && !joined)
        _regroup();
    if (joined && !(_link_up & (1u << cpu_slot)))
    {
        // The CPU's own link to the switch is fixed.
        _ports[cpu_slot].link_info = EthLinkInfo(EthSpeed.s1000m, true);
        set_link(cpu_slot, true);
    }
    // The IPQ6010's front MACs don't follow their PHYs by themselves.
    version (IPQ6010)
        enum follow = true;
    else
        enum follow = false;
    foreach (port; 0 .. num_front_ports)
    {
        // Read again for each port, as a link callback may have closed the CPU's.
        if (!_ports[port].rx && !(follow && _ports[cpu_slot].rx))
            continue;
        EthLinkInfo info;
        bool lost;
        immutable up = port_link(_timer, port, info, lost);
        immutable was_up = (_link_up & (1u << port)) != 0;
        if (was_up)
        {
            // The callback may close or reopen the port, so a bounced link comes back up on the next sample.
            if (lost || !up)
                set_link(port, false);
        }
        else if (up)
        {
            _ports[port].link_info = info;
            set_link(port, true);
        }
    }
}

void set_link(uint port, bool up)
{
    immutable bit = 1u << port;
    _link_up = cast(ubyte)(up ? _link_up | bit : _link_up & ~bit);
    version (IPQ6010)
    {
        if (port < cpu_slot)
            set_port_mac(port, up, _ports[port].link_info);
    }
    if (_ports[port].link)
        _ports[port].link(_ports[port].context, up ? EthLinkEvent.up : EthLinkEvent.down);
}
