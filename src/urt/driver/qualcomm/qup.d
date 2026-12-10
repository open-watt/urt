// The BLSP1 QUP core, shared by its SPI and I2C modes: clocks, the state machine and the FIFOs. See Linux's IPQ clock drivers and spi-qup.c.
module urt.driver.qualcomm.qup;

import urt.time : get_time, usecs;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum uint qup_config = 0x0000;
enum uint qup_state = 0x0004;
enum uint qup_io_m_modes = 0x0008;
enum uint qup_sw_reset = 0x000C;
enum uint qup_operational = 0x0018;
enum uint qup_error_flags = 0x001C;
enum uint qup_operational_mask = 0x0028;
enum uint qup_mx_output_cnt = 0x0100;
enum uint qup_output_fifo = 0x0110;
enum uint qup_mx_write_cnt = 0x0150;
enum uint qup_mx_input_cnt = 0x0200;
enum uint qup_mx_read_cnt = 0x0208;
enum uint qup_input_fifo = 0x0218;

enum uint config_mini_core_mask = 0xF << 8, config_no_input = 1 << 7, config_no_output = 1 << 6, config_n = 0x1F;
enum uint state_reset = 0, state_run = 1, state_pause = 3;
enum uint io_m_pack_en = 1 << 15, io_m_unpack_en = 1 << 14, io_m_mode_mask = 3 << 12 | 3 << 10;
enum uint op_in_service = 1 << 9, op_out_service = 1 << 8, op_in_fifo_not_empty = 1 << 5;

// GPLL0/16 for 50 MHz or more, else the fastest XO division at or under the request; slower needs the RCG's M/N counter.
uint qup_clock_on(uint apps_cbcr, uint apps_rcgr, uint frequency)
{
    version (IPQ4018)
        enum fast = false;
    else
        immutable fast = frequency >= gpll0_hz / 16;
    immutable source_hz = fast ? gpll0_hz : xo_hz;
    immutable divider = fast ? rcg_divider_max : (2 * xo_hz + frequency - 1) / frequency - 1;
    if (divider > rcg_divider_max)
        return 0;
    gcc(branch_ena_vote, gcc(branch_ena_vote) | blsp1_ahb_vote);
    gcc(apps_rcgr + rcg_cfg, (fast ? rcg_src_gpll0 : rcg_src_xo) << 8 | divider);
    gcc(apps_rcgr, gcc(apps_rcgr) | rcg_update);
    gcc(apps_cbcr, gcc(apps_cbcr) | clock_enable);
    // Linux's clk-rcg2 and clk-branch poll an update for 500 us and a branch for 200 us.
    immutable deadline = get_time() + 500.usecs;
    while ((gcc(apps_rcgr) & rcg_update) | ((gcc(apps_cbcr) | gcc(blsp1_ahb_halt)) & clock_off))
    {
        if (get_time() >= deadline)
            return 0;
    }
    return divider < 2 ? source_hz : 2 * source_hz / (divider + 1);
}

struct Qup
{
nothrow @nogc:
    size_t base;

    uint opIndex(uint offset) const
        => volatileLoad(cast(uint*)(base + offset));

    void opIndexAssign(uint value, uint offset) const
    {
        volatileStore(cast(uint*)(base + offset), value);
    }

    // PAUSE to RESET takes two writes of CLEAR, per the QUP spec as quoted by Linux.
    bool set_state(uint state) const
    {
        if (!wait_valid())
            return false;
        immutable current = this[qup_state];
        if ((current & state_mask) == state_pause && state == state_reset)
        {
            this[qup_state] = state_clear;
            this[qup_state] = state_clear;
        }
        else
            this[qup_state] = (current & ~state_mask) | state;
        return wait_valid();
    }

    // FIFO capacity in words, one per 32-bit FIFO entry.
    size_t fifo_words() const
    {
        immutable modes = this[qup_io_m_modes];
        immutable out_block = modes & 3, out_fifo = (modes >> 2) & 7, in_block = (modes >> 5) & 3, in_fifo = (modes >> 7) & 7;
        immutable out_bytes = (out_block ? out_block * 16 : 4) * (2 << out_fifo);
        immutable in_bytes = (in_block ? in_block * 16 : 4) * (2 << in_fifo);
        return (out_bytes < in_bytes ? out_bytes : in_bytes) / 4;
    }

private:
    // Linux allows ten sleeps of 1 to 2 us for a state change.
    bool wait_valid() const
    {
        immutable deadline = get_time() + 20.usecs;
        while (!(this[qup_state] & state_valid))
        {
            if (get_time() >= deadline)
                return false;
        }
        return true;
    }
}


private:

version (IPQ4018)
{
    enum uint xo_hz = 48_000_000;
    enum uint branch_ena_vote = 0x06000;
}
else
{
    enum uint xo_hz = 24_000_000;
    enum uint branch_ena_vote = 0x0b004;
}
enum uint gpll0_hz = 800_000_000;
enum uint rcg_src_xo = 0, rcg_src_gpll0 = 1;
// CFG is `source << 8 | divider`, with the divider in half steps less one.
enum uint rcg_divider_max = 31;

enum size_t gcc_base = 0x0180_0000;
enum uint blsp1_ahb_halt = 0x01008;
enum uint rcg_cfg = 4;
enum uint rcg_update = 1 << 0;
enum uint clock_enable = 1 << 0, clock_off = 1u << 31, blsp1_ahb_vote = 1 << 10;
enum uint state_valid = 1 << 2, state_mask = 3, state_clear = 2;

uint gcc(uint offset) => volatileLoad(cast(uint*)(gcc_base + offset));

void gcc(uint offset, uint value)
{
    volatileStore(cast(uint*)(gcc_base + offset), value);
}
