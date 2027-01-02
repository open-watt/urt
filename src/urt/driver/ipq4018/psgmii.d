module urt.driver.ipq4018.psgmii;

import core.volatile : volatileLoad, volatileStore;
import urt.driver.ipq4018.ess : ess_block_ports, ess_loop_ports;
import urt.driver.qualcomm.ethernet : num_front_ports;
import urt.driver.qualcomm.timer : GenericTimer;

nothrow @nogc:

enum uint calibration_restart = 1000;

struct Calibration
{
    nothrow @nogc:

    uint advance(const ref GenericTimer timer)
    {
        enum uint clock = 0x0181_2010, reset = 0x0181_2008, tcsr_ess_interface = 0x0195_3000;
        switch (step)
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
            ess_block_ports();
            step = Step.release_phy;
            return 50;
        case Step.ready:
            return 0;
        default:
            return advance_mdio(timer);
        }
    }

private:

    // A lane of the PSGMII sometimes comes up deaf, which leaves one jack receiving nothing until the next reset. So each
    // PHY sends frames that the switch loops back to it, and a calibration that loses any is done again.
    enum Step { start, clock, release_pll, phy_reset, pll_ready, freeze_phy, assert_ess, release_ess, wait_soc, soc_pll,
                release_phy, copper, join_broadcast, loop, looped, send, sent, errors, stop, leave_broadcast, ready }
    Step step;
    uint index, phy;
    bool issued, timing_mdio, deaf;
    ubyte retries;
    ulong deadline, mdio_deadline;

    enum uint max_retries = 10;
    enum uint psgmii_phy = 5, combo_phy = num_front_ports - 1, broadcast_phy = 0x1f;
    enum uint test_frames = 0x1000, test_frame_bytes = 1504;

    struct Command { ubyte reg; ushort value; }
    struct Sequence
    {
        immutable(Command)[] commands;
        uint first_phy, last_phy;
        bool reads; // the last command is a read
    }

    enum immutable(Command)[] basic(ubyte reg, ushort value) = [Command(reg, value)];
    // Clause 45 registers are reached through registers 13 and 14.
    enum immutable(Command)[] extended(ushort device, ushort reg, ushort value) =
        [Command(13, device), Command(14, reg), Command(13, 0x4000 | device), Command(14, value)];

    static immutable Sequence[Step.ready] sequences = [
        Step.phy_reset: Sequence(basic!(0, 0x005b) ~ basic!(0, 0x001b) ~ basic!(0, 0x005b), psgmii_phy, psgmii_phy),
        Step.pll_ready: Sequence(extended!(1, 0x28, 0), psgmii_phy, psgmii_phy, true),
        Step.freeze_phy: Sequence(basic!(0x1a, 0x2230), psgmii_phy, psgmii_phy),
        Step.release_phy: Sequence(basic!(0x1a, 0x3230) ~ basic!(0, 0x005f), psgmii_phy, psgmii_phy),
        Step.copper: Sequence(basic!(0x1f, 0x8500), combo_phy, combo_phy),
        Step.join_broadcast: Sequence(extended!(7, 0x8028, 0x801f), 0, num_front_ports - 1),
        Step.loop: Sequence(basic!(0, 0x1840) ~ extended!(7, 0x8021, test_frames) ~ extended!(7, 0x8062, test_frame_bytes) ~
                            basic!(0x10, 0x6800) ~ basic!(0, 0x9000) ~ basic!(0, 0x4140), broadcast_phy, broadcast_phy),
        Step.looped: Sequence(basic!(0x11, 0), 0, num_front_ports - 1, true),
        Step.send: Sequence(extended!(7, 0x8029, 0) ~ extended!(7, 0x8029, 3) ~ extended!(7, 0x8020, 0xa000), broadcast_phy, broadcast_phy),
        Step.sent: Sequence(extended!(7, 0x802e, 0), 0, num_front_ports - 1, true),
        Step.errors: Sequence(extended!(7, 0x802f, 0), 0, num_front_ports - 1, true),
        Step.stop: Sequence(extended!(7, 0x8021, 0) ~ extended!(7, 0x8029, 0) ~ extended!(7, 0x8020, 0) ~
                            basic!(0x10, 0x6860) ~ basic!(0, 0x9040), broadcast_phy, broadcast_phy),
        Step.leave_broadcast: Sequence(extended!(7, 0x8028, 0x001f), 0, num_front_ports - 1),
    ];

    uint advance_mdio(const ref GenericTimer timer)
    {
        enum uint mdio = 0x0009_0000;
        const sequence = &sequences[step];
        if (phy < sequence.first_phy)
            phy = sequence.first_phy;
        if (!timing_mdio)
        {
            mdio_deadline = timer.read() + timer.ticks_at(100_000_000);
            timing_mdio = true;
        }
        if (read(mdio + 0x50) & (1 << 16))
            return wait_until(timer, mdio_deadline);
        if (!issued)
        {
            const cmd = sequence.commands[index];
            const reading = sequence.reads && index + 1 == sequence.commands.length;
            write(mdio + 0x40, read(mdio + 0x40) & ~(1u << 8));
            write(mdio + 0x44, phy << 8 | cmd.reg);
            if (!reading)
                write(mdio + 0x48, cmd.value);
            write(mdio + 0x50, reading ? 0x100 : 0x101);
            issued = true;
            return 1;
        }
        issued = timing_mdio = false;
        if (++index < sequence.commands.length)
            return 1;
        index = 0;
        immutable value = sequence.reads ? read(mdio + 0x4c) & 0xffff : 0;
        switch (step)
        {
        case Step.pll_ready:
            if (!(value & 1))
                return wait_until(timer, deadline, 10);
            break;
        case Step.looped:
            if (!(value & (1 << 10)) && timer.read() < deadline)
                return 8;
            break;
        case Step.sent:
            deaf |= value != test_frames;
            break;
        case Step.errors:
            deaf |= value != 0;
            break;
        default:
            break;
        }
        if (phy++ < sequence.last_phy)
            return 1;
        phy = 0;
        return finish(timer);
    }

    uint finish(const ref GenericTimer timer)
    {
        uint delay = 1;
        switch (step)
        {
        case Step.phy_reset:
            deadline = timer.read() + timer.ticks_at(1_000_000_000);
            break;
        case Step.pll_ready:
            delay = 50;
            break;
        case Step.release_phy:
            delay = 200;
            break;
        case Step.loop:
            ess_loop_ports(true);
            deadline = timer.read() + timer.ticks_at(1_000_000_000);
            break;
        case Step.send:
            delay = 60; // 4096 frames take 50 ms
            break;
        case Step.leave_broadcast:
            ess_loop_ports(false);
            if (!deaf || retries == max_retries)
                break;
            deaf = false;
            ++retries;
            step = Step.phy_reset;
            return delay;
        default:
            break;
        }
        step = cast(Step)(step + 1);
        return delay;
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
