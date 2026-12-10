module urt.driver.qualcomm.ethernet;

import urt.driver.ethernet : EthernetConfig, EthLinkCallback, EthLinkEvent, EthLinkInfo, EthReadyCallback, EthRxCallback, EthRxInfo, EthSpeed, eth_max_frame;
import urt.driver.qualcomm.timer : GenericTimer;

version (IPQ4018)
    import urt.driver.ipq4018.ports;
else version (IPQ6010)
    import urt.driver.ipq6010.ports;

nothrow @nogc:

// The SoC's switch core fronts five QCA8075 copper ports. EDMA names a frame's source port on receive and takes
// its egress port on transmit, so callers see plain frames plus a front-port number.
enum uint num_ethernet = 1;
enum bool has_eth_timestamp = false;
enum bool has_eth_gigabit = true;
enum bool has_eth_pin_select = false;
enum bool has_eth_tx_checksum = false;

// What a chip's switch_start() reports: pending asks to be called again soon, failed not before the next open or service.
enum SwitchStart : ubyte
{
    failed,
    pending,
    running,
}

uint eth_hw_ports(uint mac)
    => num_front_ports;

bool eth_hw_open(uint mac, uint port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    if (!ensure_started() && _start == SwitchStart.failed)
        return false;
    _ports[port] = Port(rx, link, context);
    _ports[port].promiscuous = cfg.promiscuous;
    eth_hw_get_hardware_address(mac, port, _ports[port].address);
    _enabled |= 1u << port;
    return true;
}

bool eth_hw_close(uint mac, uint port)
{
    immutable bit = 1u << port;
    _enabled &= ~bit;
    if (_link_up & bit)
        set_link(port, false);
    _ports[port] = Port.init;
    return true;
}

bool eth_hw_tx(uint mac, uint port, const(ubyte)[] frame, bool insert_checksum)
    => !insert_checksum && _start == SwitchStart.running && (_link_up & (1u << port)) && transmit(_timer, switch_port(port), frame);

bool eth_hw_checksum_insertable(uint mac, uint port, const(ubyte)[] frame)
    => false;

// Front port n takes the base address plus n.
bool eth_hw_get_hardware_address(uint mac, uint port, ref ubyte[6] address)
{
    if (_base_mac == typeof(_base_mac).init)
        return false;
    address = _base_mac;
    immutable low = (address[3] << 16 | address[4] << 8 | address[5]) + port;
    address[3] = cast(ubyte)(low >> 16);
    address[4] = cast(ubyte)(low >> 8);
    address[5] = cast(ubyte)low;
    return true;
}

void set_base_address(ref const ubyte[6] address)
{
    _base_mac = address;
}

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
    => (ensure_started() || _start == SwitchStart.pending) && set_port_groups(groups);

void eth_hw_set_ready_callback(EthReadyCallback callback)
{
    set_rx_ready(callback);
}

bool eth_hw_service(uint mac, size_t budget)
{
    if (_start == SwitchStart.running && tx_stalled(_timer))
        _start = SwitchStart.failed;
    if (!ensure_started())
    {
        foreach (port; 0 .. num_front_ports)
            if (_link_up & (1u << port))
                set_link(port, false);
        return _start == SwitchStart.pending;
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
        // TODO: a completion attributed to no front port is dropped uncounted.
        if (!source || source > num_front_ports)
            continue;
        Port* p = &_ports[front_port(source)];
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
__gshared ubyte[6] _base_mac;
__gshared ubyte _enabled, _link_up;
__gshared SwitchStart _start;

bool ensure_started()
{
    if (_start != SwitchStart.running)
    {
        _timer = GenericTimer.from_cpu();
        _start = switch_start(_timer);
    }
    return _start == SwitchStart.running;
}

// TODO: no link interrupt is known for the QCA8075, so links are sampled when the MAC is serviced.
void service_links()
{
    immutable now = _timer.read();
    if (now - _links_polled < _timer.ticks_at(100_000_000))
        return;
    _links_polled = now;
    foreach (port; 0 .. num_front_ports)
    {
        immutable bit = 1u << port;
        if (!(_enabled & bit))
            continue;
        EthLinkInfo info;
        bool lost;
        immutable up = port_link(_timer, port, info, lost);
        immutable was_up = (_link_up & bit) != 0;
        if (was_up && (lost || !up))
            set_link(port, false);
        if (up && (lost || !was_up))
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
    set_port_mac(port, up, _ports[port].link_info);
    if (_ports[port].link)
        _ports[port].link(_ports[port].context, up ? EthLinkEvent.up : EthLinkEvent.down);
}
