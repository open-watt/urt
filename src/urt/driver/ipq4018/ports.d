module urt.driver.ipq4018.ports;

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.ipq4018.datapath : start_dma;
import urt.driver.ipq4018.ess : ess_port, ess_port_link, ess_set_port_groups;
import urt.driver.ipq4018.psgmii : Calibration, calibration_restart;
import urt.driver.qualcomm.ethernet : SwitchStart;
import urt.driver.qualcomm.timer : GenericTimer;

public import urt.driver.ipq4018.datapath : poll_rx, set_rx_ready, transmit, tx_stalled;
public import urt.driver.ipq4018.ess : num_front_ports;

nothrow @nogc:

alias switch_port = ess_port;
alias front_port = ess_port;

// Calibrates the PSGMII link, which resets the ESS, then starts the rings and the switch. Each call takes
// at most one step of the calibration and never waits for the next.
SwitchStart switch_start(const ref GenericTimer timer)
{
    _running = false;
    immutable now = timer.read();
    if (now < _step_due)
        return _waiting;
    uint delay = _calibration.advance(timer, psgmii_phy);
    if (!delay)
    {
        _calibration = Calibration.init;
        if (start_dma())
        {
            _running = true;
            return SwitchStart.running;
        }
        delay = calibration_restart;
    }
    _step_due = now + timer.ticks_at(delay * 1_000_000UL);
    _waiting = delay < calibration_restart ? SwitchStart.pending : SwitchStart.failed;
    return _waiting;
}

bool port_link(const ref GenericTimer, uint port, out EthLinkInfo info, out bool lost)
    => ess_port_link(port, info);

// The ESS port MACs resolve speed and duplex themselves.
void set_port_mac(uint port, bool up, const ref EthLinkInfo info)
{
}

bool set_port_groups(scope const(ubyte)[] groups)
    => ess_set_port_groups(groups, _running);

private:

enum uint psgmii_phy = 5;

__gshared Calibration _calibration;
__gshared ulong _step_due;
__gshared SwitchStart _waiting;
__gshared bool _running;
