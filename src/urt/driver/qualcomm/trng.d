// The PRNG block, per Linux's qcom-rng.c.
module urt.driver.qualcomm.trng;

import urt.driver.qualcomm.gcc;
import urt.time : get_time, MonoTime, msecs;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

// Takes at most 10 ms. After a failure, `dst` may be partly written and must not be used.
bool trng_read(ubyte[] dst)
{
    immutable deadline = get_time() + 10.msecs;
    if (!_enabled && !enable(deadline))
        return false;

    while (dst.length)
    {
        uint word;
        if (!next(word, deadline))
            return false;
        const n = dst.length < 4 ? dst.length : 4;
        foreach (i; 0 .. n)
            dst[i] = cast(ubyte)(word >> (8 * i));
        dst = dst[n .. $];
    }
    return true;
}


private:

version (IPQ4018)
    enum size_t prng_base = 0x0002_2000;
else
    enum size_t prng_base = 0x000e_3000;

enum uint prng_data_out = 0x0000;
enum uint prng_status = 0x0004;
enum uint prng_lfsr_cfg = 0x0100;
enum uint prng_config = 0x0104;

enum uint status_data_avail = 1 << 0;
enum uint lfsr_cfg_mask = 0xffff, lfsr_cfg_clocks = 0xdddd;
enum uint config_hw_enable = 1 << 1;

enum uint prng_ahb_halt = 0x13004;
enum uint prng_ahb_vote = 1 << 8;

__gshared bool _enabled;
__gshared uint _last;

uint prng(uint offset)
    => volatileLoad(cast(uint*)(prng_base + offset));

void prng(uint offset, uint value)
{
    volatileStore(cast(uint*)(prng_base + offset), value);
}

bool enable(MonoTime deadline)
{
    gcc(branch_ena_vote, gcc(branch_ena_vote) | prng_ahb_vote);
    while (gcc(prng_ahb_halt) & clock_off)
    {
        if (get_time() >= deadline)
            return false;
    }

    // On the IPQ6010 the secure firmware owns this setup.
    version (IPQ4018)
    {
        // The boot loader starts it. It must not be reset here: it stays silent after that.
        prng(prng_lfsr_cfg, (prng(prng_lfsr_cfg) & ~lfsr_cfg_mask) | lfsr_cfg_clocks);
        prng(prng_config, prng(prng_config) | config_hw_enable);
    }

    // The first word is never handed out; it primes the repetition check.
    _enabled = raw(_last, deadline);
    return _enabled;
}

bool raw(out uint word, MonoTime deadline)
{
    bool ready;
    do
    {
        ready = (prng(prng_status) & status_data_avail) != 0;
        if (get_time() >= deadline)
            return false;
    }
    while (!ready);
    word = prng(prng_data_out);
    return word != 0;
}

bool next(out uint word, MonoTime deadline)
{
    if (!raw(word, deadline) || word == _last)
        return false;
    _last = word;
    return true;
}
