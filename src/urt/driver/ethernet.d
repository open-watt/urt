module urt.driver.ethernet;

import urt.mem.page : Page;
import urt.result : Result, InternalResult;

version (Espressif)
    public import urt.driver.esp32.ethernet;
else version (MT7621)
    public import urt.driver.mt7621.ethernet;
else version (Qualcomm)
    public import urt.driver.qualcomm.ethernet;
else version (CH32)
    public import urt.driver.ch32.ethernet;
else
{
    enum uint num_ethernet = 0;
    enum bool has_eth_timestamp = false;
    enum bool has_eth_gigabit = false;
    enum bool has_eth_pin_select = false;
    enum bool has_eth_tx_checksum = false;
    enum bool has_eth_trunk = false;
}

nothrow @nogc:


enum size_t eth_max_frame = 1522;   // 1500 payload + 14 header + 4 VLAN + 4 FCS

// Drivers that send from pages pass whole pages both ways, whose data is the frame; the others lend bytes.
enum bool has_eth_pages = __traits(compiles, eth_hw_tx(0, 0, cast(Page*)null, false));
alias EthFrame = EthFrameType!has_eth_pages;

// MAC to PHY data interface. platform_default takes the reference wiring of the part.
enum EthPhyInterface : ubyte
{
    platform_default,
    rmii,
    rgmii,
}

// Who sources the RMII 50MHz reference clock.
enum EthClockMode : ubyte
{
    platform_default,
    external,   // PHY or oscillator drives the MAC
    output,     // MAC drives the PHY from an internal PLL
}

enum EthPhy : ubyte
{
    generic,
    yt8531,     // Motorcomm gigabit: drops autonegotiation on reset, and needs its RGMII clock delays set
}

enum EthSpeed : ubyte
{
    s10m,
    s100m,
    s1000m,
}

enum EthLinkEvent : ubyte
{
    down,
    up,
}

struct EthernetConfig
{
    // -1 everywhere means the reference wiring of the part; phy_address -1 probes the bus.
    EthPhy phy;
    byte phy_address = -1;
    byte mdc_gpio = -1;
    byte mdio_gpio = -1;
    byte phy_reset_gpio = -1;
    EthPhyInterface phy_interface;
    EthClockMode clock_mode;
    byte clock_gpio = -1;
    byte clock_loopback_gpio = -1;  // where an output clock re-enters a MAC with no internal loopback
    // With has_eth_pin_select. RMII: tx_en txd0 txd1 crs_dv rxd0 rxd1.
    // RGMII: tx_ctl txd0-3 rx_ctl rxd0-3 rx_clk tx_clk.
    align(4) byte[12] data_gpio = -1;
    bool promiscuous = true;
    bool flow_control;
    bool timestamp;     // hardware receive timestamps; needs has_eth_timestamp
    bool tx_checksum;   // allow eth_tx to ask for checksum insertion; needs has_eth_tx_checksum
    ushort rx_headroom; // reserved before each received frame; needs has_eth_pages
}

struct EthLinkInfo
{
    EthSpeed speed;
    bool full_duplex;
}

struct EthTime
{
    uint seconds;
    uint nanoseconds;
}

struct EthRxInfo
{
    EthTime timestamp;  // when the SFD crossed the MAC, on the MAC clock
    bool has_timestamp;
    bool checksum_verified; // the MAC checked the IP header and TCP or UDP checksum of this frame
}

// Delivered by eth_service() for each frame received on the port. Frame starts at the
// destination address and carries no FCS. The callee owns a page; bytes are valid only until the
// callback returns.
alias EthRxCallback = void function(void* context, EthFrame frame, ref const EthRxInfo info) nothrow @nogc;

// Delivered by eth_service() on each link transition of the port.
alias EthLinkCallback = void function(void* context, EthLinkEvent event) nothrow @nogc;

// Same contract as WifiReadyCallback: may fire from task or interrupt
// context, must only signal or schedule service, never re-enter the driver.
alias EthReadyCallback = void function() nothrow @nogc;

// A MAC is a switch with eth_ports(mac) front ports, one when it is wired to a single PHY. A port
// is what opens, sends, receives and reports link; the MAC comes up with its first and goes down
// with its last. A switch's front ports are isolated until they are opened, each on its own once
// eth_set_port_groups has been called, or all as one: port eth_ports(mac), the CPU's own, connects them
// to it and to each other in hardware while it is open, and then no other port of the switch opens.
struct EthPort
{
    ubyte mac = ubyte.max;
    ubyte port;
}

// How a switch forwards between one of its front ports and the others.
struct EthSwitchPort
{
    ubyte group;    // 0 stands alone, to and from the CPU only; ports sharing a group also forward to each other
    ubyte trunk;    // 0 is none; ports sharing a trunk are one link to the rest of their group; needs has_eth_trunk
}

bool is_open(ref const EthPort p) pure
    => p.mac != ubyte.max;


void eth_init()
{
    static if (__traits(compiles, eth_hw_init()))
        eth_hw_init();
}

void eth_set_ready_callback(EthReadyCallback cb)
{
    static if (num_ethernet > 0)
        eth_hw_set_ready_callback(cb);
}

// The device name of the MAC, "eth0" where the platform does not name its own.
const(char)[] eth_name(ubyte mac)
{
    if (mac >= num_ethernet)
        return null;
    static if (__traits(compiles, eth_hw_name(mac)))
        return eth_hw_name(mac);
    else
    {
        static assert(num_ethernet <= 1);
        return "eth0";
    }
}

// The device name of the switch behind the MAC, null when it has none.
const(char)[] eth_switch_name(ubyte mac)
{
    static if (__traits(compiles, eth_hw_switch_name(mac)))
        return mac < num_ethernet ? eth_hw_switch_name(mac) : null;
    else
        return null;
}

uint eth_ports(ubyte mac)
{
    static if (num_ethernet == 0)
        return 0;
    else
        return mac < num_ethernet ? eth_hw_ports(mac) : 0;
}

// The MAC takes the configuration of the first port opened on it. Link events arrive asynchronously after open.
Result eth_open(ref EthPort p, ubyte mac, ubyte port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
    {
        if (p.is_open)
            return InternalResult.already_exists;
        if (mac >= num_ethernet)
            return InternalResult.invalid_parameter;
        immutable count = eth_hw_ports(mac);
        immutable whole = count > 1 && port == count;
        if (port >= count && !whole)
            return InternalResult.invalid_parameter;
        if (cfg.timestamp && !has_eth_timestamp)
            return InternalResult.unsupported;
        if (cfg.tx_checksum && !has_eth_tx_checksum)
            return InternalResult.unsupported;
        if (cfg.phy_interface == EthPhyInterface.rgmii && !has_eth_gigabit)
            return InternalResult.unsupported;
        assert(count < 32);
        if (_open_ports[mac] & (whole ? uint.max : (1u << port) | (1u << count)))
            return InternalResult.already_exists;
        if (!eth_hw_open(mac, port, cfg, rx, link, context))
            return InternalResult.failed;
        _open_ports[mac] |= 1u << port;
        p = EthPort(mac, port);
        return Result.success;
    }
}

// On failure the handle stays open and the close is to be retried; nothing was released.
Result eth_close(ref EthPort p)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
    {
        if (!p.is_open)
            return Result.success;
        if (!eth_hw_close(p.mac, p.port))
            return InternalResult.failed;
        _open_ports[p.mac] &= ~(1u << p.port);
    }
    p = EthPort.init;
    return Result.success;
}

// Bytes are copied before return. A page costs the caller one reference on success, dropped once the frame is sent;
// on failure it comes back unchanged. Checksum insertion requires a zeroed TCP or UDP checksum field.
Result eth_tx(ref EthPort p, EthFrame frame, bool insert_checksum = false)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
    {
        static if (has_eth_pages)
            immutable length = frame.data.length;
        else
            immutable length = frame.length;
        if (length < 14 || length > eth_max_frame)
            return InternalResult.invalid_parameter;
        return eth_hw_tx(p.mac, p.port, frame, insert_checksum) ? Result.success : InternalResult.failed;
    }
}

// Requires a valid frame; checks hardware layout support, not protocol validity.
bool eth_checksum_insertable(ref const EthPort p, const(ubyte)[] frame)
{
    static if (num_ethernet == 0)
        return false;
    else
        return eth_hw_checksum_insertable(p.mac, p.port, frame);
}

// The factory address of the port; needs no open port.
Result eth_get_hardware_address(ubyte mac, ubyte port, ref ubyte[6] address)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
    {
        if (mac >= num_ethernet || port >= eth_hw_ports(mac))
            return InternalResult.invalid_parameter;
        return eth_hw_get_hardware_address(mac, port, address) ? Result.success : InternalResult.failed;
    }
}

Result eth_set_address(ref EthPort p, ref const ubyte[6] address)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
        return eth_hw_set_address(p.mac, p.port, address) ? Result.success : InternalResult.failed;
}

Result eth_set_promiscuous(ref EthPort p, bool enable)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
        return eth_hw_set_promiscuous(p.mac, p.port, enable) ? Result.success : InternalResult.failed;
}

// Valid once a link-up event has been delivered for the port.
Result eth_get_link(ref EthPort p, ref EthLinkInfo info)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
        return eth_hw_get_link(p.mac, p.port, info) ? Result.success : InternalResult.failed;
}

// Forces the link when autonegotiate is false. The MAC only accepts this while
// stopped, so the link drops and renegotiates around the change.
Result eth_set_link_mode(ref EthPort p, bool autonegotiate, EthSpeed speed, bool full_duplex)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
    {
        if (speed == EthSpeed.s1000m && !has_eth_gigabit)
            return InternalResult.unsupported;
        return eth_hw_set_link_mode(p.mac, p.port, autonegotiate, speed, full_duplex) ? Result.success : InternalResult.failed;
    }
}

// The complete forwarding state of a MAC's front ports. Grouped ports learn addresses and still flood to the CPU.
// Trunks the switch can't form are refused before anything changes.
Result eth_set_port_groups(ubyte mac, scope const(EthSwitchPort)[] ports)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
    {
        if (mac >= num_ethernet || ports.length != eth_hw_ports(mac) || !trunks_valid(ports))
            return InternalResult.invalid_parameter;
        if (ports.length < 2)
            return InternalResult.unsupported;
        static if (!has_eth_trunk)
        {
            foreach (ref p; ports)
            {
                if (p.trunk)
                    return InternalResult.unsupported;
            }
        }
        if (_open_ports[mac] >> ports.length)
            return InternalResult.already_exists;
        static if (__traits(compiles, eth_hw_set_port_groups(mac, ports)))
            return eth_hw_set_port_groups(mac, ports) ? Result.success : InternalResult.failed;
        else
            return InternalResult.unsupported;
    }
}

// Deliver queued frames and link events of every port on the MAC in caller context; returns true
// when work remains after budget callbacks, false for a MAC with no port open.
bool eth_service(ubyte mac, size_t budget = 32)
{
    static if (num_ethernet == 0)
        return false;
    else
        return mac < num_ethernet && _open_ports[mac] != 0 && eth_hw_service(mac, budget);
}

uint eth_take_rx_drops(ref EthPort p)
{
    static if (num_ethernet == 0)
        assert(false, "no ethernet MAC on this platform");
    else
        return eth_hw_take_rx_drops(p.mac, p.port);
}

// The IEEE 1588 clock of the MAC. It free-runs from zero once timestamping is
// enabled; disciplining it against a grandmaster is the protocol above this.
static if (has_eth_timestamp)
{
    Result eth_get_time(ubyte mac, ref EthTime time)
        => eth_hw_get_time(mac, time) ? Result.success : InternalResult.failed;

    Result eth_set_time(ubyte mac, ref const EthTime time)
        => eth_hw_set_time(mac, time) ? Result.success : InternalResult.failed;

    // ppb is relative to the nominal clock rate.
    Result eth_adjust_frequency(ubyte mac, int ppb)
        => eth_hw_adjust_frequency(mac, ppb) ? Result.success : InternalResult.failed;
}


private:

template EthFrameType(bool pages)
{
    static if (pages)
        alias EthFrameType = Page*;
    else
        alias EthFrameType = const(ubyte)[];
}

static if (num_ethernet > 0)
    __gshared uint[num_ethernet] _open_ports;

bool trunks_valid(scope const(EthSwitchPort)[] ports) pure
{
    foreach (i, ref p; ports)
    {
        if (!p.trunk)
            continue;
        if (!p.group)
            return false;
        foreach (ref q; ports[0 .. i])
        {
            if (q.trunk == p.trunk && q.group != p.group)
                return false;
        }
    }
    return true;
}

static assert(() {
    byte[12] pins = 3;
    auto cfg = EthernetConfig(EthPhy.generic, 1, 2, 3, 4, EthPhyInterface.rmii, EthClockMode.output, 5, 6, pins, false, true, false, true);
    return cfg.clock_loopback_gpio == 6 && cfg.data_gpio == pins && cfg.tx_checksum && cfg.rx_headroom == 0;
}());

static assert(trunks_valid([EthSwitchPort(1), EthSwitchPort(1, 1), EthSwitchPort(1, 1), EthSwitchPort(2, 2)]));
static assert(!trunks_valid([EthSwitchPort(0, 1), EthSwitchPort(1)]));
static assert(!trunks_valid([EthSwitchPort(1, 1), EthSwitchPort(2, 1)]));
