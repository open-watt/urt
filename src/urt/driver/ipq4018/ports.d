module urt.driver.ipq4018.ports;

import urt.driver.ethernet : EthLinkInfo;
import urt.driver.ipq4018.datapath : signal_ready, start_dma;
import urt.driver.ipq4018.ess : ess_port, ess_port_link;
import urt.driver.ipq4018.psgmii : Calibration, calibration_restart;
import urt.driver.qualcomm.ethernet : SwitchStart;
import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.timer : mtime_read, oneshot_set, TimerRequest;

public import urt.driver.ipq4018.datapath : poll_rx, set_rx_ready, transmit;
public import urt.driver.ipq4018.ess : flush_addresses = ess_flush_addresses, join_ports = ess_join_ports, set_port_peers = ess_set_peers, set_trunks = ess_set_trunks;

nothrow @nogc:

alias switch_port = ess_port;
alias front_port = ess_port;

SwitchStart switch_start(const ref GenericTimer)
{
    final switch (_stage)
    {
    case Stage.idle:
        return calibrate(0);
    case Stage.calibrating:
        return SwitchStart.pending;
    case Stage.calibrated:
        _stage = Stage.idle;
        return start_dma() ? SwitchStart.running : calibrate(calibration_restart);
    }
}

bool port_link(const ref GenericTimer, uint port, out EthLinkInfo info, out bool)
    => ess_port_link(port, info);

private:

enum uint psgmii_phy = 5;

enum Stage : ubyte
{
    idle,
    calibrating,
    calibrated,
}

__gshared Calibration _calibration;
__gshared TimerRequest _step;
__gshared Stage _stage;

SwitchStart calibrate(uint delay_ms)
{
    _calibration = Calibration.init;
    _stage = Stage.calibrating;
    if (oneshot_set(_step, mtime_read() + delay_ms * 1_000_000UL, &step))
        return SwitchStart.pending;
    _stage = Stage.idle;
    return SwitchStart.failed;
}

// Runs in the timer interrupt.
void step(void*)
{
    const timer = GenericTimer.from_cpu();
    immutable delay_ms = _calibration.advance(timer, psgmii_phy);
    if (delay_ms && oneshot_set(_step, mtime_read() + delay_ms * 1_000_000UL, &step))
        return;
    _stage = delay_ms ? Stage.idle : Stage.calibrated;
    signal_ready();
}
