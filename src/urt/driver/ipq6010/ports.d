module urt.driver.ipq6010.ports;

import urt.driver.ethernet : EthLinkInfo, EthSpeed;
import urt.driver.ipq6010.datapath : start_dma;
import urt.driver.ipq6010.mdio : mdio_clock_running, mdio_read;
import urt.driver.ipq6010.ppe : ppe_init;
import urt.driver.qualcomm.ethernet : SwitchStart;
import urt.driver.qualcomm.timer : GenericTimer;

public import urt.driver.ipq6010.datapath : poll_rx, set_rx_ready, transmit, tx_stalled;
public import urt.driver.ipq6010.ppe : num_front_ports, set_port_groups = ppe_set_port_groups, set_port_mac = ppe_set_mac;

nothrow @nogc:

// Front port n is PPE port n + 1.
uint switch_port(uint front)
    => front + 1;

uint front_port(uint ppe_port)
    => ppe_port - 1;

SwitchStart switch_start(const ref GenericTimer timer)
    => start_dma(timer) && (_switch_ready || switch_init(timer)) ? SwitchStart.running : SwitchStart.failed;

// BMSR's link bit latches low: the first read tells whether the link dropped since the last sample, the second is the live state.
bool port_link(const ref GenericTimer timer, uint port, out EthLinkInfo info, out bool lost)
{
    enum ushort link_status = 1 << 2, resolved = 1 << 11, full_duplex = 1 << 13;
    immutable phy = _phy_base + port;
    ushort latched, bmsr, status;
    if (!mdio_read(timer, phy, 1, latched) || !mdio_read(timer, phy, 1, bmsr) || bmsr == ushort.max || !(bmsr & link_status))
        return false;
    if (!mdio_read(timer, phy, 0x11, status) || status == ushort.max || !(status & resolved) || (status >> 14) > EthSpeed.s1000m)
        return false;
    lost = !(latched & link_status);
    info = EthLinkInfo(cast(EthSpeed)(status >> 14), (status & full_duplex) != 0);
    return true;
}

private:

__gshared ubyte _phy_base;
__gshared bool _switch_ready;

// Every front port starts standalone with its MAC off; a port's MAC runs while its link is up.
bool switch_init(const ref GenericTimer timer)
{
    if (!find_qca8075(timer))
        return false;
    ppe_init();
    _switch_ready = true;
    return true;
}

bool find_qca8075(const ref GenericTimer timer)
{
    if (!mdio_clock_running())
        return false;
    uint consecutive;
    foreach (phy; 0u .. 32u)
    {
        ushort high, low;
        if (!mdio_read(timer, phy, 2, high) || !mdio_read(timer, phy, 3, low))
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
