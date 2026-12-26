module urt.driver.qualcomm.ethernet;

import urt.driver.ethernet : EthernetConfig, EthLinkCallback, EthLinkEvent, EthLinkInfo, EthReadyCallback, EthRxCallback, EthRxInfo, EthSpeed, eth_max_frame;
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

// A pending chip finishes on its own and rings the ready callback; a failed one is retried by the next open or service.
enum SwitchStart : ubyte
{
    failed,
    pending,
    running,
}

const(char)[] eth_hw_name(uint mac)
    => "switch0";

uint eth_hw_ports(uint mac)
    => num_front_ports;

bool eth_hw_open(uint mac, uint port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    if (!rx || (!ensure_started() && _start == SwitchStart.failed))
        return false;
    _ports[port] = Port(rx, link, context);
    _ports[port].promiscuous = cfg.promiscuous;
    apply_groups();
    return true;
}

bool eth_hw_close(uint mac, uint port)
{
    _link_up &= ~(1u << port);
    version (IPQ6010)
        set_port_mac(port, false, _ports[port].link_info);
    _ports[port] = Port.init;
    apply_groups();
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

bool eth_hw_set_port_groups(uint mac, scope const(ubyte)[] groups)
{
    _groups[] = groups[];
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
        foreach (port; 0 .. num_front_ports)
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
        Port* p = &_ports[port];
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

__gshared Port[num_front_ports] _ports;
__gshared GenericTimer _timer;
__gshared ulong _links_polled;
align(8) __gshared ubyte[eth_max_frame] _frame;
__gshared ubyte[num_front_ports] _groups, _applied;
__gshared uint _flush_pending;
__gshared ubyte _link_up;
__gshared SwitchStart _start;

bool ensure_started()
{
    if (_start != SwitchStart.running)
    {
        _timer = GenericTimer.from_cpu();
        _start = switch_start(_timer);
        if (_start == SwitchStart.running)
            apply_groups();
    }
    return _start == SwitchStart.running;
}

bool apply_groups()
{
    ubyte[num_front_ports] next;
    foreach (port, ref group; next)
    {
        foreach (other; 0 .. num_front_ports)
        {
            if (other != port && _ports[port].rx && _ports[other].rx && _groups[other] == _groups[port])
                group = _groups[port];
        }
    }
    if (_start != SwitchStart.running || (next == _applied && !_flush_pending))
        return true;
    // No port joins a new peer until every port has dropped the peers it is leaving.
    foreach (port; 0 .. num_front_ports)
    {
        immutable kept = _applied[port] == next[port];
        if (!kept)
            _flush_pending |= 1u << switch_port(port);
        set_port_peers(port, peers(_applied, port) & peers(next, port), kept && next[port] != 0);
    }
    version (IPQ6010)
    {
        foreach (port; 0 .. num_front_ports)
            set_port_domain(port, peers(next, port));
    }
    if (!flush_addresses(_flush_pending))
    {
        foreach (port; 0 .. num_front_ports)
        {
            if (_applied[port] != next[port])
                _applied[port] = 0;
        }
        return false;
    }
    _flush_pending = 0;
    foreach (port; 0 .. num_front_ports)
        set_port_peers(port, peers(next, port), next[port] != 0);
    _applied = next;
    return true;
}

// The other ports of a port's group, as a mask of switch ports.
uint peers(ref const ubyte[num_front_ports] groups, uint port)
{
    uint mask;
    foreach (other; 0 .. num_front_ports)
    {
        if (groups[port] && other != port && groups[other] == groups[port])
            mask |= 1u << switch_port(other);
    }
    return mask;
}

// TODO: no link interrupt is known for the QCA8075, so links are sampled when the MAC is serviced.
void service_links()
{
    immutable now = _timer.read();
    if (now - _links_polled < _timer.ticks_at(100_000_000))
        return;
    _links_polled = now;
    if (_flush_pending)
        apply_groups();
    foreach (port; 0 .. num_front_ports)
    {
        if (!_ports[port].rx)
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
        set_port_mac(port, up, _ports[port].link_info);
    if (_ports[port].link)
        _ports[port].link(_ports[port].context, up ? EthLinkEvent.up : EthLinkEvent.down);
}
