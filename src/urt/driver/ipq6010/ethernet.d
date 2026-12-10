module urt.driver.ipq6010.ethernet;

import urt.driver.ethernet : EthernetConfig, EthLinkCallback, EthLinkEvent, EthLinkInfo, EthReadyCallback, EthRxCallback, EthRxInfo, EthSpeed, eth_max_frame;
import urt.driver.ipq6010.datapath : poll_rx, set_rx_ready, start_dma, transmit, tx_stalled;
import urt.driver.ipq6010.mdio : mdio_clock_running, mdio_read;
import urt.driver.ipq6010.ppe : num_front_ports, ppe_init, ppe_set_mac, ppe_set_port_groups;
import urt.driver.qualcomm.timer : GenericTimer;

nothrow @nogc:

// The PPE switch core fronts five QCA8075 copper ports. EDMA carries a preheader with every frame that
// names its source port on receive and its egress port on transmit, so callers see plain frames plus a front-port number.
enum uint num_ethernet = 1;
enum bool has_eth_timestamp = false;
enum bool has_eth_gigabit = true;
enum bool has_eth_pin_select = false;
enum bool has_eth_tx_checksum = false;

uint eth_hw_ports(uint mac)
    => num_front_ports;

bool eth_hw_open(uint mac, uint port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    if (!ensure_started())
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
    => !insert_checksum && _started && (_link_up & (1u << port)) && transmit(_timer, port + 1, frame);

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
    => ensure_started() && ppe_set_port_groups(groups);

void eth_hw_set_ready_callback(EthReadyCallback callback)
{
    set_rx_ready(callback);
}

bool eth_hw_service(uint mac, size_t budget)
{
    if (_started && tx_stalled(_timer))
        _started = false;
    if (!ensure_started())
    {
        foreach (port; 0 .. num_front_ports)
            if (_link_up & (1u << port))
                set_link(port, false);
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
            _started = false;
            return true;
        }
        if (!consumed)
            return false;
        // TODO: a completion the preheader attributes to no port is dropped uncounted.
        if (!source)
            continue;
        Port* p = &_ports[source - 1];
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
__gshared ubyte _enabled, _link_up, _phy_base;
__gshared bool _started, _switch_ready;

bool ensure_started()
{
    if (!_started)
    {
        _timer = GenericTimer.from_cpu();
        _started = start_dma(_timer) && (_switch_ready || switch_init());
    }
    return _started;
}

// Every front port starts standalone with its MAC off; a port's MAC runs while its link is up.
bool switch_init()
{
    if (!find_qca8075())
        return false;
    ppe_init();
    _switch_ready = true;
    return true;
}

bool find_qca8075()
{
    if (!mdio_clock_running())
        return false;
    uint consecutive;
    foreach (phy; 0u .. 32u)
    {
        ushort high, low;
        if (!mdio_read(_timer, phy, 2, high) || !mdio_read(_timer, phy, 3, low))
            return false;
        consecutive = ((cast(uint)high << 16) | low) == 0x004d_d0b1 ? consecutive + 1 : 0;
        if (consecutive == num_front_ports)
        {
            _phy_base = cast(ubyte)(phy + 1 - num_front_ports);
            return true;
        }
    }
    return false;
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
        immutable up = phy_link(_phy_base + port, info, lost);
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

// BMSR's link bit latches low: the first read tells whether the link dropped since the last sample, the second is the live state.
bool phy_link(uint phy, out EthLinkInfo info, out bool lost)
{
    enum ushort link_status = 1 << 2, resolved = 1 << 11, full_duplex = 1 << 13;
    ushort latched, bmsr, status;
    if (!mdio_read(_timer, phy, 1, latched) || !mdio_read(_timer, phy, 1, bmsr) || bmsr == ushort.max || !(bmsr & link_status))
        return false;
    if (!mdio_read(_timer, phy, 0x11, status) || status == ushort.max || !(status & resolved) || (status >> 14) > EthSpeed.s1000m)
        return false;
    lost = !(latched & link_status);
    info = EthLinkInfo(cast(EthSpeed)(status >> 14), (status & full_duplex) != 0);
    return true;
}

void set_link(uint port, bool up)
{
    immutable bit = 1u << port;
    _link_up = cast(ubyte)(up ? _link_up | bit : _link_up & ~bit);
    ppe_set_mac(port, up, _ports[port].link_info);
    if (_ports[port].link)
        _ports[port].link(_ports[port].context, up ? EthLinkEvent.up : EthLinkEvent.down);
}
