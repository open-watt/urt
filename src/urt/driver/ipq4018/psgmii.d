module urt.driver.ipq4018.psgmii;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.qualcomm.timer : GenericTimer;

nothrow @nogc:

// advance() returns a delay in milliseconds, or zero once both PLLs have locked and the external PHYs can
// carry traffic. A delay of calibration_restart means a step timed out and the sequence starts over.
enum uint calibration_restart = 1000;

struct Calibration
{
    nothrow @nogc:

    uint advance(const ref GenericTimer timer, uint phy)
    {
        enum uint clock = 0x0181_2010, reset = 0x0181_2008, tcsr_ess_interface = 0x0195_3000;
        final switch (step)
        {
        case Step.start:
            write(tcsr_ess_interface, 0); // All five PHYs use PSGMII.
            write(clock, read(clock) | 1);
            deadline = timer.read() + timer.ticks_at(100_000_000);
            step = Step.clock;
            return 1;
        case Step.clock:
            if (read(clock) & (1u << 31))
                return wait_until(timer, deadline);
            write(0x0009_878c, 0x2803);
            write(0x0009_809c, 0x4ada);
            step = Step.release_pll;
            return 10;
        case Step.release_pll:
            write(0x0009_809c, 0x0ada);
            step = Step.phy_reset;
            return 10;
        case Step.phy_reset:
        case Step.pll_address:
        case Step.freeze_phy:
        case Step.release_phy:
            return advance_mdio(timer, phy);
        case Step.assert_ess:
            write(reset, read(reset) | 1);
            step = Step.release_ess;
            return 10;
        case Step.release_ess:
            write(reset, read(reset) & ~1u);
            step = Step.wait_soc;
            return 100;
        case Step.wait_soc:
            deadline = timer.read() + timer.ticks_at(100_000_000);
            step = Step.soc_pll;
            goto case Step.soc_pll;
        case Step.soc_pll:
            if (!(read(0x0009_80a0) & 1))
                return wait_until(timer, deadline);
            step = Step.release_phy;
            return 50;
        case Step.ready:
            return 0;
        }
    }

private:

    enum Step { start, clock, release_pll, phy_reset, pll_address, freeze_phy,
                assert_ess, release_ess, wait_soc, soc_pll, release_phy, ready }
    Step step;
    uint index;
    bool issued, timing_mdio;
    ulong deadline, mdio_deadline;

    struct Command { ubyte reg; ushort value; }
    static immutable Command[] reset_phy = [Command(0, 0x005b), Command(0, 0x001b), Command(0, 0x005b)];
    static immutable Command[] check_pll = [Command(13, 1), Command(14, 0x28), Command(13, 0x4001), Command(14, 0)];
    static immutable Command[] freeze = [Command(0x1a, 0x2230)];
    static immutable Command[] release = [Command(0x1a, 0x3230), Command(0, 0x005f)];

    uint advance_mdio(const ref GenericTimer timer, uint phy)
    {
        immutable(Command)[] sequence;
        switch (step)
        {
        case Step.phy_reset: sequence = reset_phy; break;
        case Step.pll_address: sequence = check_pll; break;
        case Step.freeze_phy: sequence = freeze; break;
        case Step.release_phy: sequence = release; break;
        default: assert(0);
        }
        enum uint mdio = 0x0009_0000;
        if (!timing_mdio)
        {
            mdio_deadline = timer.read() + timer.ticks_at(100_000_000);
            timing_mdio = true;
        }
        if (read(mdio + 0x50) & (1 << 16))
            return wait_until(timer, mdio_deadline);
        if (!issued)
        {
            const cmd = sequence[index];
            const reading = step == Step.pll_address && index + 1 == sequence.length;
            write(mdio + 0x40, read(mdio + 0x40) & ~(1u << 8));
            write(mdio + 0x44, phy << 8 | cmd.reg);
            if (!reading)
                write(mdio + 0x48, cmd.value);
            write(mdio + 0x50, reading ? 0x100 : 0x101);
            issued = true;
            return 1;
        }
        issued = timing_mdio = false;
        if (++index < sequence.length)
            return 1;
        index = 0;
        switch (step)
        {
        case Step.phy_reset:
            deadline = timer.read() + timer.ticks_at(1_000_000_000);
            step = Step.pll_address;
            return 1;
        case Step.pll_address:
            if (!(read(mdio + 0x4c) & 1))
                return wait_until(timer, deadline, 10);
            step = Step.freeze_phy;
            return 50;
        case Step.freeze_phy:
            step = Step.assert_ess;
            return 1;
        case Step.release_phy:
            step = Step.ready;
            return 200;
        default: assert(0);
        }
    }

    uint wait_until(const ref GenericTimer timer, ulong limit, uint delay = 1)
    {
        if (timer.read() < limit)
            return delay;
        this = Calibration.init;
        return calibration_restart;
    }
}

private:
uint read(uint address) => volatileLoad(cast(uint*)address);
void write(uint address, uint value) { volatileStore(cast(uint*)address, value); }
