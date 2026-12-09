module urt.driver.qualcomm.ethernet;

import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.ethernet : EthernetConfig, EthLinkInfo, EthLinkEvent, EthSpeed, EthRxCallback, EthLinkCallback, EthReadyCallback, EthRxInfo, eth_max_frame;

version (IPQ4018)
    import urt.driver.ipq4018.datapath : start_dma, poll_rx, transmit, tx_stalled, set_rx_ready;
else version (IPQ6010)
    import urt.driver.ipq6010.datapath : start_dma, poll_rx, transmit, tx_stalled;

nothrow @nogc:

enum uint num_ethernet = 1;
enum bool has_eth_timestamp = false;
enum bool has_eth_gigabit = true;
enum bool has_eth_pin_select = false;
enum bool has_eth_tx_checksum = false;

uint eth_hw_ports(ubyte) => 1;

bool eth_hw_open(ubyte, ubyte port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    if (port != cpu_port || !ensure_started())
        return false;
    _port.open = true;
    _port.context = context;
    _port.rx = rx;
    _port.link = link;
    _port.promiscuous = cfg.promiscuous;
    _port.address = _hardware_address;
    return true;
}

bool eth_hw_close(ubyte, ubyte port)
{
    if (port != cpu_port)
        return false;
    // Keep ownership of the shared rings across OpenWatt interface restarts.
    _port = Port.init;
    return true;
}

bool eth_hw_tx(ubyte, ubyte port, const(ubyte)[] frame, bool insert_checksum) => port == cpu_port && !insert_checksum && frame.length <= eth_max_frame && _started && _port.up && transmit(_timer, cpu_port, frame);

bool eth_hw_checksum_insertable(ubyte, ubyte, const(ubyte)[]) => false;

bool eth_hw_get_hardware_address(ubyte, ubyte port, ref ubyte[6] address)
{
    if (port != cpu_port || _hardware_address == typeof(_hardware_address).init)
        return false;
    address = _hardware_address;
    return true;
}

void set_conduit_address(ref const ubyte[6] address)
{
    _hardware_address = address;
}

bool eth_hw_set_address(ubyte, ubyte port, ref const ubyte[6] address)
{
    if (port != cpu_port)
        return false;
    _port.address = address;
    return true;
}

bool eth_hw_set_promiscuous(ubyte, ubyte port, bool enable)
{
    if (port != cpu_port)
        return false;
    _port.promiscuous = enable;
    return true;
}

bool eth_hw_get_link(ubyte, ubyte port, ref EthLinkInfo info)
{
    if (port != cpu_port)
        return false;
    info = _link_info;
    return _started && _port.up;
}

bool eth_hw_set_link_mode(ubyte, ubyte, bool, EthSpeed, bool) => false;

// The board supplies external reachability for this conduit. Deliver the
// resulting Ethernet event from eth_service, like other Ethernet backends.
void set_conduit_link(bool up, const ref EthLinkInfo info)
{
    _link_info = info;
    _conduit_up = up;
}

void eth_hw_set_ready_callback(EthReadyCallback callback)
{
    version (IPQ4018)
        set_rx_ready(callback);
    // IPQ6010's bring-up driver services EDMA from the application's heartbeat.
}

bool eth_hw_service(ubyte, size_t budget)
{
    if (!_port.open)
        return false;
    if (_started && tx_stalled(_timer))
        _started = false;
    immutable ready = ensure_started();
    immutable up = ready && _conduit_up;
    if (_port.up != up)
    {
        _port.up = up;
        if (_port.link)
            _port.link(_port.context, _port.up ? EthLinkEvent.up : EthLinkEvent.down);
    }
    if (!ready || !_port.open)
        return false;

    const EthRxInfo info;
    foreach (i; 0 .. budget)
    {
        bool consumed, restart;
        immutable length = poll_rx(_frame[], consumed, restart);
        if (restart)
        {
            ++_port.drops;
            _started = false;
            return false;
        }
        if (!consumed)
            return false;
        if (!length)
            ++_port.drops;
        else if (_port.up && _port.rx && (_port.promiscuous || (_frame[0] & 1) || _frame[0 .. 6] == _port.address[]))
            _port.rx(_port.context, _frame[0 .. length], info);
    }
    return budget != 0;
}

uint eth_hw_take_rx_drops(ubyte, ubyte port)
{
    if (port != cpu_port)
        return 0;
    immutable drops = _port.drops;
    _port.drops = 0;
    return drops;
}

private:

enum ubyte cpu_port = 0;

struct Port
{
    EthRxCallback rx;
    EthLinkCallback link;
    void* context;
    ubyte[6] address;
    uint drops;
    bool open, up, promiscuous;
}

__gshared Port _port;
align(8) __gshared ubyte[eth_max_frame] _frame;
__gshared EthLinkInfo _link_info;
__gshared GenericTimer _timer;
__gshared bool _started, _conduit_up;
__gshared ubyte[6] _hardware_address;

bool ensure_started()
{
    if (!_started)
    {
        _timer = GenericTimer.from_cpu();
        _started = start_dma(_timer);
    }
    return _started;
}
